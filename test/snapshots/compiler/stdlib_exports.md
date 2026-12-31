# META
source_lines=173
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/stdlib_exports.mdk — which modules of the standard library export a name
-- a program left unbound, for the "did you forget to import" hint of its resolve errors.

import frontend.ast.{Decl(..)}
import frontend.parser.{parseResult}
import frontend.resolve_repeats.{foldRepeats}
import frontend.resolve_error.{ResError(..)}
import frontend.resolve_refs.{
  withStdlibExports, hintableUnboundNames, exportedValueNames, exportedTypeNames
}
import frontend.import_qualifier.{moduleQualifier}
import list.{last, partition}
import support.char.{isIdentChar, containsAnyWord, containsWord, wordSetOf}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import driver.import_spelling.{readsStdlib, moduleFileOf}
import driver.missing_module.{availableModuleIds}
import support.util.{listLen, filterList, contains}
import backend.llvm_symbols as LlvmSymbols

-- ── the stdlib import hint ──────────────────────────────────────────────────
--
-- An unbound name or an unknown type that a stdlib module exports gets "did
-- you forget to import …", even when the file imports nothing.  Resolve only knows the
-- modules a program loads, so the names the rest of the stdlib exports come in
-- through `exportsFor`, an explicit argument of every analysis below: given the
-- unbound names, it returns (module id, which of them that module exports).
-- `hintResErrors` calls it only when resolve reported an unbound name, so a
-- program that resolves reads no extra module.  The CLI passes
-- `stdlibExportsReader` over the program's search roots, the playground a reader over
-- the modules it ships, and a caller with no stdlib to offer `noStdlibExports`.
export
hintResErrors : (List String -> <e> List (String, List String)) ->
  List ResError ->
  <e> List ResError
hintResErrors exportsFor errs = foldRepeats (match hintableUnboundNames errs
  [] => errs
  names => withStdlibExports (exportsFor names) errs)

export
noStdlibExports : List String -> List (String, List String)
noStdlibExports _ = []

-- The stdlib modules that export any of `names` and that an import can reach in a
-- load over the search [roots], whose last is the stdlib directory.
export
stdlibExportsReader : List String ->
  List String ->
  <IO> List (String, List String)
stdlibExportsReader roots names = match last roots
  None => []
  Some stdlibDir =>
    sourcesMentioning stdlibDir (availableModuleIds stdlibDir) names
      |> flatMap ((mid, src) =>
        exportsNamed names mid (keptExports "\{stdlibDir}/\{mid}" src))
      |> filter ((mid, _) => readsStdlib roots mid)

-- What each stdlib file was last found to export, by root and module id, beside
-- the text that was parsed.  The language server and `medaka mcp` ask for an
-- import hint at every analysis that reports an unbound name, and parsing the
-- modules that spell the name is all the answer costs.  An entry answers only
-- for the text it holds, so a file that changed is parsed again.
stdlibExportsRef : Ref (OrdMap (String, Option (List String)))
stdlibExportsRef = Ref omEmpty

keptExports : String -> String -> Option (List String)
keptExports key src =
  let parse _ =
    let exported = moduleExports src
    stdlibExportsRef := omInsert key (src, exported) !stdlibExportsRef
    exported
  match omLookup key !stdlibExportsRef
    Some (parsed, exported) => if parsed == src then exported else parse ()
    None => parse ()

-- The source of each module of `ids` under `root` whose text mentions one of
-- `names`, keyed by module id.  This is how an unbound name's import hint reads
-- the stdlib, so it runs only after resolve has reported an unbound name: a
-- program that resolves reads none of these files.  A module exports a name
-- only if its text spells the name as a word of its own, so a module that does
-- not is spared the parser; an unreadable file contributes nothing.
export
sourcesMentioning : String ->
  List String ->
  List String ->
  <IO> List (String, String)
sourcesMentioning _ _ [] = []
sourcesMentioning root ids names =
  flatMap (sourceMentioning root names (spellsOneOf names)) ids

-- Whether a text spells one of [names].  A search for one name costs far less than a walk
-- over the text's words, which costs the same for any number of them.
spellsOneOf : List String -> String -> Bool
spellsOneOf names =
  if listLen names < 16 then
    src => any (n => spellsName n src) names
  else
    let (words, others) = partition isWord names
    let sought = wordSetOf words
    src => containsAnyWord sought src || any (n => spellsName n src) others

sourceMentioning : String ->
  List String ->
  (String -> Bool) ->
  String ->
  <IO> List (String, String)
sourceMentioning root names spelled mid = match moduleFileOf [] [root] mid
  None => []
  Some file => match readFile file
    Ok src => if namesModule names mid || spelled src then [(mid, src)] else []
    Err _ => []

-- Whether one of [names] is the module [mid]'s id or the qualifier its import binds.
namesModule : List String -> String -> Bool
namesModule names mid =
  contains mid names || contains (moduleQualifier mid) names

-- Whether `src` can hold a declaration of `n`.  The substring search answers
-- for most modules without reading them twice; a name that is not written as
-- one identifier (an operator) has no word boundary to look for.
spellsName : String -> String -> Bool
spellsName n src =
  isSome (stringIndexOf n src) && (not (isWord n) || containsWord n src)

isWord : String -> Bool
isWord n = all isIdentChar (stringToChars n)

-- (module id, which of `names` it exports) for each module source given, with
-- modules that export none of them, or fail to parse, left out.  A module that
-- one of `names` names (`namesModule`) is kept with what it exports of them, none
-- included: an unbound `list` in `list.get`, or `List` in `List.get`, is answered
-- with the module (`hintFromExports`).
export
exportsAmong : List String ->
  List (String, String) ->
  List (String, List String)
exportsAmong names srcs = flatMap (moduleExportsAmong names) srcs

moduleExportsAmong : List String ->
  (String, String) ->
  List (String, List String)
moduleExportsAmong names (mid, src) = exportsNamed names mid (moduleExports src)

-- The value and type names a module's source exports, or `None` when it does
-- not parse.
moduleExports : String -> Option (List String)
moduleExports src = match parseResult src
  Err _ => None
  Ok decls => Some (exportedValueNames decls ++ exportedTypeNames decls)

exportsNamed : List String ->
  String ->
  Option (List String) ->
  List (String, List String)
exportsNamed _ _ None = []
exportsNamed names mid (Some exported) =
  match filterList (n => contains n names) exported
    [] => if namesModule names mid then [(mid, [])] else []
    found => [(mid, found)]

-- `hintResErrors` over the per-file resolve errors of a module graph, with one
-- `exportsFor` call for the names unbound anywhere in it.
export
hintResErrorPairs : (List String -> <e> List (String, List String)) ->
  List (String, List ResError) ->
  <e> List (String, List ResError)
hintResErrorPairs exportsFor pairs =
  match hintableUnboundNames (flatMap snd pairs)
    [] => map ((file, errs) => (file, foldRepeats errs)) pairs
    names =>
      let exports = exportsFor names
      map
        ((file, errs) => (file, foldRepeats (withStdlibExports exports errs)))
        pairs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "resolve_repeats") ((mem "foldRepeats" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "withStdlibExports" false) (mem "hintableUnboundNames" false) (mem "exportedValueNames" false) (mem "exportedTypeNames" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "partition" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false) (mem "containsAnyWord" false) (mem "containsWord" false) (mem "wordSetOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "readsStdlib" false) (mem "moduleFileOf" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "availableModuleIds" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "hintResErrors" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "hintResErrors" ((PVar "exportsFor") (PVar "errs")) (EApp (EVar "foldRepeats") (EMatch (EApp (EVar "hintableUnboundNames") (EVar "errs")) (arm (PList) () (EVar "errs")) (arm (PVar "names") () (EApp (EApp (EVar "withStdlibExports") (EApp (EVar "exportsFor") (EVar "names"))) (EVar "errs"))))))
(DTypeSig true "noStdlibExports" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "noStdlibExports" (PWild) (EListLit))
(DTypeSig true "stdlibExportsReader" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibExportsReader" ((PVar "roots") (PVar "names")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "stdlibDir")) () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "sourcesMentioning") (EVar "stdlibDir")) (EApp (EVar "availableModuleIds") (EVar "stdlibDir"))) (EVar "names")) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "src"))) (EApp (EApp (EApp (EVar "exportsNamed") (EVar "names")) (EVar "mid")) (EApp (EApp (EVar "keptExports") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (EVar "src")))))) (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EVar "readsStdlib") (EVar "roots")) (EVar "mid"))))))))
(DTypeSig false "stdlibExportsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stdlibExportsRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "keptExports" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "keptExports" ((PVar "key") (PVar "src")) (EBlock (DoLet false true (PVar "parse") (ELam (PWild) (EBlock (DoLet false false (PVar "exported") (EApp (EVar "moduleExports") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "stdlibExportsRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "src") (EVar "exported"))) (EUnOp "!" (EVar "stdlibExportsRef"))))) (DoExpr (EVar "exported"))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "stdlibExportsRef"))) (arm (PCon "Some" (PTuple (PVar "parsed") (PVar "exported"))) () (EIf (EBinOp "==" (EVar "parsed") (EVar "src")) (EVar "exported") (EApp (EVar "parse") (ELit LUnit)))) (arm (PCon "None") () (EApp (EVar "parse") (ELit LUnit)))))))
(DTypeSig true "sourcesMentioning" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "sourcesMentioning" (PWild PWild (PList)) (EListLit))
(DFunDef false "sourcesMentioning" ((PVar "root") (PVar "ids") (PVar "names")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "sourceMentioning") (EVar "root")) (EVar "names")) (EApp (EVar "spellsOneOf") (EVar "names")))) (EVar "ids")))
(DTypeSig false "spellsOneOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellsOneOf" ((PVar "names")) (EIf (EBinOp "<" (EApp (EVar "listLen") (EVar "names")) (ELit (LInt 16))) (ELam ((PVar "src")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "spellsName") (EVar "n")) (EVar "src")))) (EVar "names"))) (EBlock (DoLet false false (PTuple (PVar "words") (PVar "others")) (EApp (EApp (EVar "partition") (EVar "isWord")) (EVar "names"))) (DoLet false false (PVar "sought") (EApp (EVar "wordSetOf") (EVar "words"))) (DoExpr (ELam ((PVar "src")) (EBinOp "||" (EApp (EApp (EVar "containsAnyWord") (EVar "sought")) (EVar "src")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "spellsName") (EVar "n")) (EVar "src")))) (EVar "others"))))))))
(DTypeSig false "sourceMentioning" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "sourceMentioning" ((PVar "root") (PVar "names") (PVar "spelled") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EListLit (EVar "root"))) (EVar "mid")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "file")) () (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Ok" (PVar "src")) () (EIf (EBinOp "||" (EApp (EApp (EVar "namesModule") (EVar "names")) (EVar "mid")) (EApp (EVar "spelled") (EVar "src"))) (EListLit (ETuple (EVar "mid") (EVar "src"))) (EListLit))) (arm (PCon "Err" PWild) () (EListLit))))))
(DTypeSig false "namesModule" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "namesModule" ((PVar "names") (PVar "mid")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "mid")) (EVar "names")) (EApp (EApp (EVar "contains") (EApp (EVar "moduleQualifier") (EVar "mid"))) (EVar "names"))))
(DTypeSig false "spellsName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellsName" ((PVar "n") (PVar "src")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "n")) (EVar "src"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isWord") (EVar "n"))) (EApp (EApp (EVar "containsWord") (EVar "n")) (EVar "src")))))
(DTypeSig false "isWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWord" ((PVar "n")) (EApp (EApp (EVar "all") (EVar "isIdentChar")) (EApp (EVar "stringToChars") (EVar "n"))))
(DTypeSig true "exportsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "exportsAmong" ((PVar "names") (PVar "srcs")) (EApp (EApp (EVar "flatMap") (EApp (EVar "moduleExportsAmong") (EVar "names"))) (EVar "srcs")))
(DTypeSig false "moduleExportsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleExportsAmong" ((PVar "names") (PTuple (PVar "mid") (PVar "src"))) (EApp (EApp (EApp (EVar "exportsNamed") (EVar "names")) (EVar "mid")) (EApp (EVar "moduleExports") (EVar "src"))))
(DTypeSig false "moduleExports" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "moduleExports" ((PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "exportedValueNames") (EVar "decls")) (EApp (EVar "exportedTypeNames") (EVar "decls")))))))
(DTypeSig false "exportsNamed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "exportsNamed" (PWild PWild (PCon "None")) (EListLit))
(DFunDef false "exportsNamed" ((PVar "names") (PVar "mid") (PCon "Some" (PVar "exported"))) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "names")))) (EVar "exported")) (arm (PList) () (EIf (EApp (EApp (EVar "namesModule") (EVar "names")) (EVar "mid")) (EListLit (ETuple (EVar "mid") (EListLit))) (EListLit))) (arm (PVar "found") () (EListLit (ETuple (EVar "mid") (EVar "found"))))))
(DTypeSig true "hintResErrorPairs" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "hintResErrorPairs" ((PVar "exportsFor") (PVar "pairs")) (EMatch (EApp (EVar "hintableUnboundNames") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "pairs"))) (arm (PList) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EVar "foldRepeats") (EVar "errs"))))) (EVar "pairs"))) (arm (PVar "names") () (EBlock (DoLet false false (PVar "exports") (EApp (EVar "exportsFor") (EVar "names"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EVar "foldRepeats") (EApp (EApp (EVar "withStdlibExports") (EVar "exports")) (EVar "errs")))))) (EVar "pairs")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("frontend" "resolve_repeats") ((mem "foldRepeats" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "withStdlibExports" false) (mem "hintableUnboundNames" false) (mem "exportedValueNames" false) (mem "exportedTypeNames" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "partition" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false) (mem "containsAnyWord" false) (mem "containsWord" false) (mem "wordSetOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "readsStdlib" false) (mem "moduleFileOf" false))))
(DUse false (UseGroup ("driver" "missing_module") ((mem "availableModuleIds" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "hintResErrors" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "hintResErrors" ((PVar "exportsFor") (PVar "errs")) (EApp (EVar "foldRepeats") (EMatch (EApp (EVar "hintableUnboundNames") (EVar "errs")) (arm (PList) () (EVar "errs")) (arm (PVar "names") () (EApp (EApp (EVar "withStdlibExports") (EApp (EVar "exportsFor") (EVar "names"))) (EVar "errs"))))))
(DTypeSig true "noStdlibExports" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "noStdlibExports" (PWild) (EListLit))
(DTypeSig true "stdlibExportsReader" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibExportsReader" ((PVar "roots") (PVar "names")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "stdlibDir")) () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "sourcesMentioning") (EVar "stdlibDir")) (EApp (EVar "availableModuleIds") (EVar "stdlibDir"))) (EVar "names")) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "src"))) (EApp (EApp (EApp (EVar "exportsNamed") (EVar "names")) (EVar "mid")) (EApp (EApp (EVar "keptExports") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (EVar "src")))))) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EVar "readsStdlib") (EVar "roots")) (EVar "mid"))))))))
(DTypeSig false "stdlibExportsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stdlibExportsRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "keptExports" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "keptExports" ((PVar "key") (PVar "src")) (EBlock (DoLet false true (PVar "parse") (ELam (PWild) (EBlock (DoLet false false (PVar "exported") (EApp (EVar "moduleExports") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "stdlibExportsRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "src") (EVar "exported"))) (EUnOp "!" (EVar "stdlibExportsRef"))))) (DoExpr (EVar "exported"))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EVar "stdlibExportsRef"))) (arm (PCon "Some" (PTuple (PVar "parsed") (PVar "exported"))) () (EIf (EBinOp "==" (EVar "parsed") (EVar "src")) (EVar "exported") (EApp (EVar "parse") (ELit LUnit)))) (arm (PCon "None") () (EApp (EVar "parse") (ELit LUnit)))))))
(DTypeSig true "sourcesMentioning" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "sourcesMentioning" (PWild PWild (PList)) (EListLit))
(DFunDef false "sourcesMentioning" ((PVar "root") (PVar "ids") (PVar "names")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "sourceMentioning") (EVar "root")) (EVar "names")) (EApp (EVar "spellsOneOf") (EVar "names")))) (EVar "ids")))
(DTypeSig false "spellsOneOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellsOneOf" ((PVar "names")) (EIf (EBinOp "<" (EApp (EVar "listLen") (EVar "names")) (ELit (LInt 16))) (ELam ((PVar "src")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "spellsName") (EVar "n")) (EVar "src")))) (EVar "names"))) (EBlock (DoLet false false (PTuple (PVar "words") (PVar "others")) (EApp (EApp (EVar "partition") (EVar "isWord")) (EVar "names"))) (DoLet false false (PVar "sought") (EApp (EVar "wordSetOf") (EVar "words"))) (DoExpr (ELam ((PVar "src")) (EBinOp "||" (EApp (EApp (EVar "containsAnyWord") (EVar "sought")) (EVar "src")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "spellsName") (EVar "n")) (EVar "src")))) (EVar "others"))))))))
(DTypeSig false "sourceMentioning" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "sourceMentioning" ((PVar "root") (PVar "names") (PVar "spelled") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EListLit (EVar "root"))) (EVar "mid")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "file")) () (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Ok" (PVar "src")) () (EIf (EBinOp "||" (EApp (EApp (EVar "namesModule") (EVar "names")) (EVar "mid")) (EApp (EVar "spelled") (EVar "src"))) (EListLit (ETuple (EVar "mid") (EVar "src"))) (EListLit))) (arm (PCon "Err" PWild) () (EListLit))))))
(DTypeSig false "namesModule" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "namesModule" ((PVar "names") (PVar "mid")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "mid")) (EVar "names")) (EApp (EApp (EVar "contains") (EApp (EVar "moduleQualifier") (EVar "mid"))) (EVar "names"))))
(DTypeSig false "spellsName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "spellsName" ((PVar "n") (PVar "src")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "n")) (EVar "src"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isWord") (EVar "n"))) (EApp (EApp (EVar "containsWord") (EVar "n")) (EVar "src")))))
(DTypeSig false "isWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWord" ((PVar "n")) (EApp (EApp (EDictApp "all") (EVar "isIdentChar")) (EApp (EVar "stringToChars") (EVar "n"))))
(DTypeSig true "exportsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "exportsAmong" ((PVar "names") (PVar "srcs")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "moduleExportsAmong") (EVar "names"))) (EVar "srcs")))
(DTypeSig false "moduleExportsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleExportsAmong" ((PVar "names") (PTuple (PVar "mid") (PVar "src"))) (EApp (EApp (EApp (EVar "exportsNamed") (EVar "names")) (EVar "mid")) (EApp (EVar "moduleExports") (EVar "src"))))
(DTypeSig false "moduleExports" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "moduleExports" ((PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "exportedValueNames") (EVar "decls")) (EApp (EVar "exportedTypeNames") (EVar "decls")))))))
(DTypeSig false "exportsNamed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "exportsNamed" (PWild PWild (PCon "None")) (EListLit))
(DFunDef false "exportsNamed" ((PVar "names") (PVar "mid") (PCon "Some" (PVar "exported"))) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "names")))) (EVar "exported")) (arm (PList) () (EIf (EApp (EApp (EVar "namesModule") (EVar "names")) (EVar "mid")) (EListLit (ETuple (EVar "mid") (EListLit))) (EListLit))) (arm (PVar "found") () (EListLit (ETuple (EVar "mid") (EVar "found"))))))
(DTypeSig true "hintResErrorPairs" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "hintResErrorPairs" ((PVar "exportsFor") (PVar "pairs")) (EMatch (EApp (EVar "hintableUnboundNames") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "pairs"))) (arm (PList) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EVar "foldRepeats") (EVar "errs"))))) (EVar "pairs"))) (arm (PVar "names") () (EBlock (DoLet false false (PVar "exports") (EApp (EVar "exportsFor") (EVar "names"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EVar "foldRepeats") (EApp (EApp (EVar "withStdlibExports") (EVar "exports")) (EVar "errs")))))) (EVar "pairs")))))))
