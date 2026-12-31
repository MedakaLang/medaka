# META
source_lines=168
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/diag_report.mdk — what a project's report shows of its files' diagnostics:
-- the sources they are rendered against, the warnings a reader can act on, and the paths
-- they are reported by.

import driver.diag_text.{ppDiagCliLines, renderTcDiags, srcLinesArr}
import driver.main_shape.{mainShapeWarnings}
import driver.diagnostic_value.{
  Severity(..), Diag(..), FileDiags(..), DiagId(..), diagIsError, diagIsWarn
}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Decl(..), Loc(..)}
import list.{last, partition}
import support.ordmap.{OrdMap, omHasKey}
import types.typecheck.{TcDiag(..)}
import driver.load_records.{LoadedDecls(..), loadedSourceOf}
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
readDiagSrc : (String, List Diag) -> <IO> FileDiags
readDiagSrc (path, []) = FileDiags { path = path, source = "", diags = [] }
readDiagSrc (path, diags) =
  let source = match loadedSourceOf path
    Some src => src
    None => resultOr "" (readFile path)
  FileDiags { path = path, source = source, diags = diags }

-- What a project's report shows of its files' warnings, and how many it leaves out.
-- A module the project owns reports every warning.  One it does not own ([foreignOf],
-- by file path: a library's module, which the reader cannot edit) reports only the
-- `compositionWarnCodes`.  [foreignOf] reads the disk, so it is asked only when some
-- warning's place depends on it.
export
projectWarnings : (Unit -> <IO> OrdMap Unit) ->
  List FileDiags ->
  <IO> (List FileDiags, Int)
projectWarnings foreignOf files =
  let warns =
    map (file => { file | diags = filter diagIsWarn file.diags }) files
  if isEmpty (flatMap ownerOnlyWarns warns) then
    (warns, 0)
  else
    let foreign = foreignOf ()
    let (theirs, _) = partition (file => omHasKey file.path foreign) warns
    (
      map (shownWarns foreign) warns,
      length (flatMap ownerOnlyWarns theirs),
    )

shownWarns : OrdMap Unit -> FileDiags -> FileDiags
shownWarns foreign file
  | omHasKey file.path foreign =
    { file | diags = filter isCompositionWarn file.diags }
  | otherwise = file

ownerOnlyWarns : FileDiags -> List Diag
ownerOnlyWarns file = filter (d => not (isCompositionWarn d)) file.diags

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
renderFileErrors : FileDiags -> List String
renderFileErrors file =
  let errs = filter diagIsError file.diags
  match errs
    [] => []
    _ => map (ppDiagCliLines (srcLinesArr file.source) file.path) errs

export
renderFileWarnings : FileDiags -> List String
renderFileWarnings file =
  let ws = filter diagIsWarn file.diags
  match ws
    [] => []
    _ => map (ppDiagCliLines (srcLinesArr file.source) file.path) ws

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
  List LoadedDecls ->
  List (String, List Diag) ->
  <IO> (List String, List String)
emitGateDiags foreignOf modsWithPath buckets =
  let files = map readDiagSrc buckets
  let (warns, _) = projectWarnings foreignOf files
  (
    flatMap renderFileErrors files,
    flatMap renderFileWarnings (warns ++ mainShapeDiags modsWithPath),
  )

-- `main`'s shape warning, renderable against the ENTRY module's own
-- file.  `mainShapeWarnings` reads `mainSchemeRef`, so the caller's elaboration
-- must already have run over this graph.
mainShapeDiags : List LoadedDecls -> <IO> List FileDiags
mainShapeDiags mods = match last mods
  None => []
  Some (LoadedDecls { path, decls, ... }) =>
    match mainShapeWarnings [] [] [] decls
      [] => []
      ws => [readDiagSrc (path, ws)]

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
relFileDiags : String -> FileDiags -> FileDiags
relFileDiags root file = { file | path = relDiagPath root file.path }
# DESUGAR
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "renderTcDiags" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "FileDiags" true) (mem "DiagId" true) (mem "diagIsError" false) (mem "diagIsWarn" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "partition" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "startsWith" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "readDiagSrc" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyEffect ("IO") None (TyCon "FileDiags"))))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PList))) (ERecordCreate "FileDiags" ((fa "path" (EVar "path")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit)))))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PVar "diags"))) (EBlock (DoLet false false (PVar "source") (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EVar "src")) (arm (PCon "None") () (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "path")))))) (DoExpr (ERecordCreate "FileDiags" ((fa "path" (EVar "path")) (fa "source" (EVar "source")) (fa "diags" (EVar "diags")))))))
(DTypeSig true "projectWarnings" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "FileDiags")) (TyCon "Int"))))))
(DFunDef false "projectWarnings" ((PVar "foreignOf") (PVar "files")) (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EVar "map") (ELam ((PVar "file")) (ERecordUpdate (EVar "file") ((fa "diags" (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EFieldAccess (EVar "file") "diags"))))))) (EVar "files"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EApp (EApp (EVar "flatMap") (EVar "ownerOnlyWarns")) (EVar "warns"))) (ETuple (EVar "warns") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "foreignOf") (ELit LUnit))) (DoLet false false (PTuple (PVar "theirs") PWild) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "file") "path")) (EVar "foreign")))) (EVar "warns"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EApp (EVar "shownWarns") (EVar "foreign"))) (EVar "warns")) (EApp (EVar "length") (EApp (EApp (EVar "flatMap") (EVar "ownerOnlyWarns")) (EVar "theirs"))))))))))
(DTypeSig false "shownWarns" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FileDiags") (TyCon "FileDiags"))))
(DFunDef false "shownWarns" ((PVar "foreign") (PVar "file")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "file") "path")) (EVar "foreign")) (ERecordUpdate (EVar "file") ((fa "diags" (EApp (EApp (EVar "filter") (EVar "isCompositionWarn")) (EFieldAccess (EVar "file") "diags"))))) (EIf (EVar "otherwise") (EVar "file") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ownerOnlyWarns" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "ownerOnlyWarns" ((PVar "file")) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isCompositionWarn") (EVar "d"))))) (EFieldAccess (EVar "file") "diags")))
(DTypeSig true "joinedOrNone" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "joinedOrNone" ((PList)) (EVar "None"))
(DFunDef false "joinedOrNone" ((PVar "ls")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EVar "ls"))))
(DTypeSig true "renderFileErrors" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileErrors" ((PVar "file")) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EFieldAccess (EVar "file") "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EFieldAccess (EVar "file") "source"))) (EFieldAccess (EVar "file") "path"))) (EVar "errs")))))))
(DTypeSig true "renderFileWarnings" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileWarnings" ((PVar "file")) (EBlock (DoLet false false (PVar "ws") (EApp (EApp (EVar "filter") (EVar "diagIsWarn")) (EFieldAccess (EVar "file") "diags"))) (DoExpr (EMatch (EVar "ws") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EFieldAccess (EVar "file") "source"))) (EFieldAccess (EVar "file") "path"))) (EVar "ws")))))))
(DTypeSig true "residualOrGeneric" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "residualOrGeneric" ((PVar "pathMap") (PVar "target") (PVar "residual")) (EMatch (EApp (EApp (EVar "renderTcDiags") (EVar "pathMap")) (EVar "residual")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "error: type error in ")) (EVar "target")) (ELit (LString " detected during elaboration; no located diagnostic is available for it")))) (arm (PVar "rendered") () (EApp (EVar "joinNl") (EVar "rendered")))))
(DTypeSig false "compositionWarnCodes" (TyApp (TyCon "List") (TyCon "DiagCode")))
(DFunDef false "compositionWarnCodes" () (EListLit (EVar "WIncomparableImpls") (EVar "WPreludeMethodShadow")))
(DTypeSig false "isCompositionWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isCompositionWarn" ((PCon "Diag" (PCon "SevWarning") (PCon "Coded" (PVar "c")) PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "elem") (EVar "c")) (EVar "compositionWarnCodes")))
(DFunDef false "isCompositionWarn" (PWild) (EVar "False"))
(DTypeSig true "emitGateDiags" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitGateDiags" ((PVar "foreignOf") (PVar "modsWithPath") (PVar "buckets")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EVar "buckets"))) (DoLet false false (PTuple (PVar "warns") PWild) (EApp (EApp (EVar "projectWarnings") (EVar "foreignOf")) (EVar "files"))) (DoExpr (ETuple (EApp (EApp (EVar "flatMap") (EVar "renderFileErrors")) (EVar "files")) (EApp (EApp (EVar "flatMap") (EVar "renderFileWarnings")) (EBinOp "++" (EVar "warns") (EApp (EVar "mainShapeDiags") (EVar "modsWithPath"))))))))
(DTypeSig false "mainShapeDiags" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags")))))
(DFunDef false "mainShapeDiags" ((PVar "mods")) (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PRec "LoadedDecls" ((rf "path" None) (rf "decls" None)) true)) () (EMatch (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "ws") () (EListLit (EApp (EVar "readDiagSrc") (ETuple (EVar "path") (EVar "ws")))))))))
(DTypeSig true "relDiagPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relDiagPath" ((PVar "root") (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")) (EVar "path")))))
(DTypeSig true "relFileDiags" (TyFun (TyCon "String") (TyFun (TyCon "FileDiags") (TyCon "FileDiags"))))
(DFunDef false "relFileDiags" ((PVar "root") (PVar "file")) (ERecordUpdate (EVar "file") ((fa "path" (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EFieldAccess (EVar "file") "path"))))))
# MARK
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "renderTcDiags" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainShapeWarnings" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "FileDiags" true) (mem "DiagId" true) (mem "diagIsError" false) (mem "diagIsWarn" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "partition" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "TcDiag" true))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "startsWith" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "readDiagSrc" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyEffect ("IO") None (TyCon "FileDiags"))))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PList))) (ERecordCreate "FileDiags" ((fa "path" (EVar "path")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit)))))
(DFunDef false "readDiagSrc" ((PTuple (PVar "path") (PVar "diags"))) (EBlock (DoLet false false (PVar "source") (EMatch (EApp (EVar "loadedSourceOf") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EVar "src")) (arm (PCon "None") () (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "path")))))) (DoExpr (ERecordCreate "FileDiags" ((fa "path" (EVar "path")) (fa "source" (EVar "source")) (fa "diags" (EVar "diags")))))))
(DTypeSig true "projectWarnings" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyCon "FileDiags")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "FileDiags")) (TyCon "Int"))))))
(DFunDef false "projectWarnings" ((PVar "foreignOf") (PVar "files")) (EBlock (DoLet false false (PVar "warns") (EApp (EApp (EMethodRef "map") (ELam ((PVar "file")) (ERecordUpdate (EVar "file") ((fa "diags" (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EFieldAccess (EVar "file") "diags"))))))) (EVar "files"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EApp (EApp (EDictApp "flatMap") (EVar "ownerOnlyWarns")) (EVar "warns"))) (ETuple (EVar "warns") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "foreignOf") (ELit LUnit))) (DoLet false false (PTuple (PVar "theirs") PWild) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "file") "path")) (EVar "foreign")))) (EVar "warns"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EApp (EVar "shownWarns") (EVar "foreign"))) (EVar "warns")) (EApp (EMethodRef "length") (EApp (EApp (EDictApp "flatMap") (EVar "ownerOnlyWarns")) (EVar "theirs"))))))))))
(DTypeSig false "shownWarns" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "FileDiags") (TyCon "FileDiags"))))
(DFunDef false "shownWarns" ((PVar "foreign") (PVar "file")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "file") "path")) (EVar "foreign")) (ERecordUpdate (EVar "file") ((fa "diags" (EApp (EApp (EMethodRef "filter") (EVar "isCompositionWarn")) (EFieldAccess (EVar "file") "diags"))))) (EIf (EVar "otherwise") (EVar "file") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ownerOnlyWarns" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "ownerOnlyWarns" ((PVar "file")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isCompositionWarn") (EVar "d"))))) (EFieldAccess (EVar "file") "diags")))
(DTypeSig true "joinedOrNone" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "joinedOrNone" ((PList)) (EVar "None"))
(DFunDef false "joinedOrNone" ((PVar "ls")) (EApp (EVar "Some") (EApp (EVar "joinNl") (EVar "ls"))))
(DTypeSig true "renderFileErrors" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileErrors" ((PVar "file")) (EBlock (DoLet false false (PVar "errs") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EFieldAccess (EVar "file") "diags"))) (DoExpr (EMatch (EVar "errs") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EFieldAccess (EVar "file") "source"))) (EFieldAccess (EVar "file") "path"))) (EVar "errs")))))))
(DTypeSig true "renderFileWarnings" (TyFun (TyCon "FileDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileWarnings" ((PVar "file")) (EBlock (DoLet false false (PVar "ws") (EApp (EApp (EMethodRef "filter") (EVar "diagIsWarn")) (EFieldAccess (EVar "file") "diags"))) (DoExpr (EMatch (EVar "ws") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EFieldAccess (EVar "file") "source"))) (EFieldAccess (EVar "file") "path"))) (EVar "ws")))))))
(DTypeSig true "residualOrGeneric" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "residualOrGeneric" ((PVar "pathMap") (PVar "target") (PVar "residual")) (EMatch (EApp (EApp (EVar "renderTcDiags") (EVar "pathMap")) (EVar "residual")) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "error: type error in ")) (EVar "target")) (ELit (LString " detected during elaboration; no located diagnostic is available for it")))) (arm (PVar "rendered") () (EApp (EVar "joinNl") (EVar "rendered")))))
(DTypeSig false "compositionWarnCodes" (TyApp (TyCon "List") (TyCon "DiagCode")))
(DFunDef false "compositionWarnCodes" () (EListLit (EVar "WIncomparableImpls") (EVar "WPreludeMethodShadow")))
(DTypeSig false "isCompositionWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isCompositionWarn" ((PCon "Diag" (PCon "SevWarning") (PCon "Coded" (PVar "c")) PWild PWild PWild PWild PWild)) (EApp (EApp (EDictApp "elem") (EVar "c")) (EVar "compositionWarnCodes")))
(DFunDef false "isCompositionWarn" (PWild) (EVar "False"))
(DTypeSig true "emitGateDiags" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitGateDiags" ((PVar "foreignOf") (PVar "modsWithPath") (PVar "buckets")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EVar "buckets"))) (DoLet false false (PTuple (PVar "warns") PWild) (EApp (EApp (EVar "projectWarnings") (EVar "foreignOf")) (EVar "files"))) (DoExpr (ETuple (EApp (EApp (EDictApp "flatMap") (EVar "renderFileErrors")) (EVar "files")) (EApp (EApp (EDictApp "flatMap") (EVar "renderFileWarnings")) (EBinOp "++" (EVar "warns") (EApp (EVar "mainShapeDiags") (EVar "modsWithPath"))))))))
(DTypeSig false "mainShapeDiags" (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "FileDiags")))))
(DFunDef false "mainShapeDiags" ((PVar "mods")) (EMatch (EApp (EVar "last") (EVar "mods")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PRec "LoadedDecls" ((rf "path" None) (rf "decls" None)) true)) () (EMatch (EApp (EApp (EApp (EApp (EVar "mainShapeWarnings") (EListLit)) (EListLit)) (EListLit)) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "ws") () (EListLit (EApp (EVar "readDiagSrc") (ETuple (EVar "path") (EVar "ws")))))))))
(DTypeSig true "relDiagPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relDiagPath" ((PVar "root") (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EBinOp "++" (EVar "root") (ELit (LString "/")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")) (EVar "path")))))
(DTypeSig true "relFileDiags" (TyFun (TyCon "String") (TyFun (TyCon "FileDiags") (TyCon "FileDiags"))))
(DFunDef false "relFileDiags" ((PVar "root") (PVar "file")) (ERecordUpdate (EVar "file") ((fa "path" (EApp (EApp (EVar "relDiagPath") (EVar "root")) (EFieldAccess (EVar "file") "path"))))))
