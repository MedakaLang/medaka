# META
source_lines=178
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/diag_report.mdk — what a project's report shows of its files' diagnostics:
-- the sources they are rendered against, the warnings a reader can act on, and the paths
-- they are reported by.

import driver.diag_text.{ppDiagCliLines, renderTcDiags, srcLinesArr}
import driver.main_shape.{mainShapeWarnings}
import driver.diagnostic_value.{
  Severity(..), Diag(..), DiagId(..), diagIsError, diagIsWarn
}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Decl(..), Loc(..)}
import list.{partition}
import support.ordmap.{OrdMap, omHasKey}
import types.typecheck.{TcDiag(..)}
import driver.loader.{loadedSourceOf}
import support.util.{joinNl, startsWith}
import backend.llvm_symbols as LlvmSymbols

-- Read each file's source for rendering.  A file with no diagnostics renders
-- nothing, so it costs no read (its source is `""`; the JSON envelope ignores
-- `src`, so a diagnostic folded in later by `cjFoldIntoFile` still serializes).
-- Otherwise the loader's own copy of the source is preferred (the bytes it
-- parsed), and the disk is read when the loader's bounded table has evicted the
-- entry or never noted the path.  On read error, use "" so diagnostics still
-- serialize (the error itself is in the diag list).
export
readDiagSrc : (String, List Diag) -> <IO> (String, String, List Diag)
readDiagSrc (path, []) = (path, "", [])
readDiagSrc (path, diags) = match loadedSourceOf path
  Some src => (path, src, diags)
  None => match readFile path
    Ok src => (path, src, diags)
    Err _ => (path, "", diags)

-- What a project's report shows of its files' warnings, and how many it leaves out.
-- A module the project owns reports every warning.  One it does not own ([foreignOf],
-- by file path: a library's module, which the reader cannot edit) reports only the
-- `compositionWarnCodes`.  [foreignOf] reads the disk, so it is asked only when some
-- warning's place depends on it.
export
projectWarnings : (Unit -> <IO> OrdMap Unit) ->
  List (String, String, List Diag) ->
  <IO> (List (String, String, List Diag), Int)
projectWarnings foreignOf triples =
  let warns =
    map ((path, src, diags) => (path, src, filter diagIsWarn diags)) triples
  if isEmpty (flatMap ownerOnlyWarns warns) then
    (warns, 0)
  else
    let foreign = foreignOf ()
    let (theirs, _) = partition ((path, _, _) => omHasKey path foreign) warns
    (
      map (shownWarns foreign) warns,
      length (flatMap ownerOnlyWarns theirs),
    )

shownWarns : OrdMap Unit ->
  (String, String, List Diag) ->
  (String, String, List Diag)
shownWarns foreign (triple@(path, src, warns))
  | omHasKey path foreign = (path, src, filter isCompositionWarn warns)
  | otherwise = triple

ownerOnlyWarns : (String, String, List Diag) -> List Diag
ownerOnlyWarns (_, _, warns) = filter (d => not (isCompositionWarn d)) warns

export
joinedOrNone : List String -> Option String
joinedOrNone [] = None
joinedOrNone ls = Some (joinNl ls)

-- A file's diagnostics rendered against its source, which is split once.  The
-- first clause keeps a clean file from being split at all: an argument is evaluated
-- before the call, so `map (ppDiagCliLines (srcLinesArr src) path) []` would split
-- it for nothing.
--
-- `path` is as the loader spells it.  `ppDiagCliLines` changes it for display
-- alone, and `locatedProjectDiags` relies on the loader's spelling.
export
renderTripleErrors : (String, String, List Diag) -> List String
renderTripleErrors (path, src, diags) =
  let errs = filter diagIsError diags
  match errs
    [] => []
    _ => map (ppDiagCliLines (srcLinesArr src) path) errs

export
renderTripleWarnings : (String, String, List Diag) -> List String
renderTripleWarnings (path, src, diags) =
  let ws = filter diagIsWarn diags
  match ws
    [] => []
    _ => map (ppDiagCliLines (srcLinesArr src) path) ws

-- What a `run` or `build` prints when the elaboration has type errors that the
-- per-module lists do not carry: the diagnostics it left standing, each located, or
-- a general line when there are none.
--
-- That line does not send the reader to `medaka check`, which may pass the same
-- program: this is reached only when no module's list had an error.
export
residualOrGeneric : List (String, String) ->
  String ->
  List (String, TcDiag) ->
  <IO> String
residualOrGeneric pathMap target residual = match renderTcDiags pathMap residual
  [] =>
    "error: type error in "
      ++ target
      ++ " detected during elaboration; no located diagnostic is available for it"
  rendered => joinNl rendered

-- The warnings about how a program's modules compose, which the program's author can
-- act on even when the module named is a library's: two instances neither of which
-- outranks the other, and a method that hides a prelude function.
export
compositionWarnCodes : List DiagCode
compositionWarnCodes = [WIncomparableImpls, WPreludeMethodShadow]

isCompositionWarn : Diag -> Bool
isCompositionWarn (Diag SevWarning (Coded c) _ _ _ _ _) =
  elem c compositionWarnCodes
isCompositionWarn _ = False

-- `frontEnd` folded from ONE elaboration: the located per-file error lines and
-- the warning lines `build` prints, rendered exactly as `check` renders them.
-- `medaka build`'s parent process runs no typecheck of its own, so this is where
-- every post-resolve diagnostic of a build comes from.
--
-- [foreignOf] names the files whose modules are not the program's own
-- (`projectWarnings`).  The main-shape warning rides last, as in `check`.
export
emitGateDiags : (Unit -> <IO> OrdMap Unit) ->
  List (String, String, List Decl) ->
  List (String, List Diag) ->
  <IO> (List String, List String)
emitGateDiags foreignOf modsWithPath buckets =
  let triples = map readDiagSrc buckets
  let (warns, _) = projectWarnings foreignOf triples
  (
    flatMap renderTripleErrors triples,
    flatMap renderTripleWarnings (warns ++ mainShapeTriple modsWithPath),
  )

-- `main`'s shape warning as a renderable triple against the ENTRY module's own
-- file.  `mainShapeWarnings` reads `mainSchemeRef`, so the caller's elaboration
-- must already have run over this graph.
mainShapeTriple : List (String, String, List Decl) ->
  <IO> List (String, String, List Diag)
mainShapeTriple mods = match lastModTriple mods
  None => []
  Some (_, path, decls) => match mainShapeWarnings [] [] [] decls
    [] => []
    ws => [readDiagSrc (path, ws)]

lastModTriple : List (String, String, List Decl) ->
  Option (String, String, List Decl)
lastModTriple [] = None
lastModTriple [m] = Some m
lastModTriple (_ :: rest) = lastModTriple rest

-- [path] below the install root, or [path] itself when it is not there: a stdlib
-- module is loaded by an absolute path, and the envelope names it `stdlib/list.mdk`
-- as it names the program's own files.
export
relDiagPath : String -> String -> String
relDiagPath root path =
  let pre = root ++ "/"
  if startsWith pre path then
    stringSlice (stringLength pre) (stringLength path) path
  else
    path

export
relDiagTriple : String ->
  (String, String, List Diag) ->
  (String, String, List Diag)
relDiagTriple root (path, src, diags) = (relDiagPath root path, src, diags)
# DESUGAR
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "renderTcDiags" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "DiagId" true) (mem "diagIsError" false) (mem "diagIsWarn" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "startsWith" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "readDiagSrc" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PList))) (ETuple (EVar "path") (ELit (LString "")) (EListLit)))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PVar "diags"))) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (ETuple (EVar "path") (EVar "src") (EVar "diags"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (ETuple (EVar "path") (EVar "src") (EVar "diags"))) (arm (PCon "Err" PWild) () (ETuple (EVar "path") (ELit (LString "")) (EVar "diags")))))))
(DTypeSig true "projectWarnings" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Int"))))))
(DFunDef false "projectWarnings" ((PVar "foreignOf") (PVar "triples")) (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (ETuple (EVar "path") (EVar "src") (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EVar "diags"))))) (EVar "triples"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EApp (EApp (EVar "flatMap") (EVar "ownerOnlyWarns")) (EVar "warns"))) (ETuple (EVar "warns") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "foreignOf") (ELit LUnit))) (DoLet false false (PTuple (PVar "theirs") PWild) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "path") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "foreign")))) (EVar "warns"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EApp (EVar "shownWarns") (EVar "foreign"))) (EVar "warns")) (EApp (EVar "length") (EApp (EApp (EVar "flatMap") (EVar "ownerOnlyWarns")) (EVar "theirs"))))))))))
(DTypeSig false "shownWarns" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "shownWarns" ((PVar "foreign") (PAs "triple" (PTuple (PVar "path") (PVar "src") (PVar "warns")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "foreign")) (ETuple (EVar "path") (EVar "src") (EApp (EApp (EVar "filter") (EVar "isCompositionWarn")) (EVar "warns"))) (EIf (EVar "otherwise") (EVar "triple") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ownerOnlyWarns" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "ownerOnlyWarns" ((PTuple PWild PWild (PVar "warns"))) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isCompositionWarn") (EVar "d"))))) (EVar "warns")))
(DTypeSig true "joinedOrNone" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "joinedOrNone" ((PList)) (EVar "None"))
(DFunDef false "joinedOrNone" ((PVar "ls")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EVar "ls"))))
(DTypeSig true "renderTripleErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderTripleErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path"))) (EVar "errs")))))))
(DTypeSig true "renderTripleWarnings" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderTripleWarnings" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EBlock (DoLet false false (PVar "ws") (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EVar "diags"))) (DoExpr (EMatch (EVar "ws") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path"))) (EVar "ws")))))))
(DTypeSig true "residualOrGeneric" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "residualOrGeneric" ((PVar "pathMap") (PVar "target") (PVar "residual")) (EMatch (EApp (EApp (EVar "renderTcDiags") (EVar "pathMap")) (EVar "residual")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "error: type error in ")) (EVar "target")) (ELit (LString " detected during elaboration; no located diagnostic is available for it")))) (arm (PVar "rendered") () (EApp (EVar "joinNl") (EVar "rendered")))))
(DTypeSig true "compositionWarnCodes" (TyApp (TyCon "List") (TyCon "DiagCode")))
(DFunDef false "compositionWarnCodes" () (EListLit (EVar "WIncomparableImpls") (EVar "WPreludeMethodShadow")))
(DTypeSig false "isCompositionWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isCompositionWarn" ((PCon "Diag" (PCon "SevWarning") (PCon "Coded" (PVar "c")) PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "elem") (EVar "c")) (EVar "compositionWarnCodes")))
(DFunDef false "isCompositionWarn" (PWild) (EVar "False"))
(DTypeSig true "emitGateDiags" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitGateDiags" ((PVar "foreignOf") (PVar "modsWithPath") (PVar "buckets")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EVar "buckets"))) (DoLet false false (PTuple (PVar "warns") PWild) (EApp (EApp (EVar "projectWarnings") (EVar "foreignOf")) (EVar "triples"))) (DoExpr (ETuple (EApp (EApp (EVar "flatMap") (EVar "renderTripleErrors")) (EVar "triples")) (EApp (EApp (EVar "flatMap") (EVar "renderTripleWarnings")) (EBinOp "++" (EVar "warns") (EApp (EVar "mainShapeTriple") (EVar "modsWithPath"))))))))
(DTypeSig false "mainShapeTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "mainShapeTriple" ((PVar "mods")) (EMatch (EApp (EVar "lastModTriple") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple PWild (PVar "path") (PVar "decls"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "ws") () (EListLit (EApp (EVar "readDiagSrc") (ETuple (EVar "path") (EVar "ws")))))))))
(DTypeSig false "lastModTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "lastModTriple" ((PList)) (EVar "None"))
(DFunDef false "lastModTriple" ((PList (PVar "m"))) (EApp (EVar "Some") (EVar "m")))
(DFunDef false "lastModTriple" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastModTriple") (EVar "rest")))
(DTypeSig true "relDiagPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relDiagPath" ((PVar "root") (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")) (EVar "path")))))
(DTypeSig true "relDiagTriple" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "relDiagTriple" ((PVar "root") (PTuple (PVar "path") (PVar "src") (PVar "diags"))) (ETuple (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EVar "path")) (EVar "src") (EVar "diags")))
# MARK
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "renderTcDiags" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "DiagId" true) (mem "diagIsError" false) (mem "diagIsWarn" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "startsWith" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "readDiagSrc" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PList))) (ETuple (EVar "path") (ELit (LString "")) (EListLit)))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PVar "diags"))) (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (ETuple (EVar "path") (EVar "src") (EVar "diags"))) (arm (PCon "None") () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (ETuple (EVar "path") (EVar "src") (EVar "diags"))) (arm (PCon "Err" PWild) () (ETuple (EVar "path") (ELit (LString "")) (EVar "diags")))))))
(DTypeSig true "projectWarnings" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Int"))))))
(DFunDef false "projectWarnings" ((PVar "foreignOf") (PVar "triples")) (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (ETuple (EVar "path") (EVar "src") (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EVar "diags"))))) (EVar "triples"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EApp (EApp (EDictApp "flatMap") (EVar "ownerOnlyWarns")) (EVar "warns"))) (ETuple (EVar "warns") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "foreignOf") (ELit LUnit))) (DoLet false false (PTuple (PVar "theirs") PWild) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "path") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "foreign")))) (EVar "warns"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EApp (EVar "shownWarns") (EVar "foreign"))) (EVar "warns")) (EApp (EMethodRef "length") (EApp (EApp (EDictApp "flatMap") (EVar "ownerOnlyWarns")) (EVar "theirs"))))))))))
(DTypeSig false "shownWarns" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "shownWarns" ((PVar "foreign") (PAs "triple" (PTuple (PVar "path") (PVar "src") (PVar "warns")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "foreign")) (ETuple (EVar "path") (EVar "src") (EApp (EApp (EMethodRef "filter") (EVar "isCompositionWarn")) (EVar "warns"))) (EIf (EVar "otherwise") (EVar "triple") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ownerOnlyWarns" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "ownerOnlyWarns" ((PTuple PWild PWild (PVar "warns"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isCompositionWarn") (EVar "d"))))) (EVar "warns")))
(DTypeSig true "joinedOrNone" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "joinedOrNone" ((PList)) (EVar "None"))
(DFunDef false "joinedOrNone" ((PVar "ls")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EVar "ls"))))
(DTypeSig true "renderTripleErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderTripleErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path"))) (EVar "errs")))))))
(DTypeSig true "renderTripleWarnings" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderTripleWarnings" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EBlock (DoLet false false (PVar "ws") (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EVar "diags"))) (DoExpr (EMatch (EVar "ws") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path"))) (EVar "ws")))))))
(DTypeSig true "residualOrGeneric" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "residualOrGeneric" ((PVar "pathMap") (PVar "target") (PVar "residual")) (EMatch (EApp (EApp (EVar "renderTcDiags") (EVar "pathMap")) (EVar "residual")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "error: type error in ")) (EVar "target")) (ELit (LString " detected during elaboration; no located diagnostic is available for it")))) (arm (PVar "rendered") () (EApp (EVar "joinNl") (EVar "rendered")))))
(DTypeSig true "compositionWarnCodes" (TyApp (TyCon "List") (TyCon "DiagCode")))
(DFunDef false "compositionWarnCodes" () (EListLit (EVar "WIncomparableImpls") (EVar "WPreludeMethodShadow")))
(DTypeSig false "isCompositionWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isCompositionWarn" ((PCon "Diag" (PCon "SevWarning") (PCon "Coded" (PVar "c")) PWild PWild PWild PWild PWild)) (EApp (EApp (EDictApp "elem") (EVar "c")) (EVar "compositionWarnCodes")))
(DFunDef false "isCompositionWarn" (PWild) (EVar "False"))
(DTypeSig true "emitGateDiags" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitGateDiags" ((PVar "foreignOf") (PVar "modsWithPath") (PVar "buckets")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EVar "buckets"))) (DoLet false false (PTuple (PVar "warns") PWild) (EApp (EApp (EVar "projectWarnings") (EVar "foreignOf")) (EVar "triples"))) (DoExpr (ETuple (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleErrors")) (EVar "triples")) (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleWarnings")) (EBinOp "++" (EVar "warns") (EApp (EVar "mainShapeTriple") (EVar "modsWithPath"))))))))
(DTypeSig false "mainShapeTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "mainShapeTriple" ((PVar "mods")) (EMatch (EApp (EVar "lastModTriple") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple PWild (PVar "path") (PVar "decls"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "ws") () (EListLit (EApp (EVar "readDiagSrc") (ETuple (EVar "path") (EVar "ws")))))))))
(DTypeSig false "lastModTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "lastModTriple" ((PList)) (EVar "None"))
(DFunDef false "lastModTriple" ((PList (PVar "m"))) (EApp (EVar "Some") (EVar "m")))
(DFunDef false "lastModTriple" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastModTriple") (EVar "rest")))
(DTypeSig true "relDiagPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relDiagPath" ((PVar "root") (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")) (EVar "path")))))
(DTypeSig true "relDiagTriple" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "relDiagTriple" ((PVar "root") (PTuple (PVar "path") (PVar "src") (PVar "diags"))) (ETuple (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EVar "path")) (EVar "src") (EVar "diags")))
