# META
source_lines=173
stages=DESUGAR,MARK
# SOURCE
-- `medaka doc`: one file rendered to stdout, or a library written as pages, an index and
-- an inventory.  The extraction and the rendering are `tools/doc.mdk`.

import driver.cli_args.{requireArgs}
import driver.cli_diagnostics.{dieMsg, orExit, seedCheckPrelude}
import fs.{errCode, isDir}
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import support.util.{testFileSuffix, endsWith, contains}
import support.stage_count.{stageExit}
import support.path.{joinPath, pathFailure}
import support.replace_file.{placePages}
import list.{sortOn}
import driver.profile_select.{carryVerbProfile}
import args.{Args(..), flagValue}
import frontend.parser.{parseResult}
import driver.source_read.{readKeptTarget}
import driver.search_roots.{targetSearchRoots}
import driver.front_gate.{entryParseErrorText}
import tools.doc.{
  runDoc, docArgSpec, ModuleDoc, computeModuleDoc, docParseError, mdName,
  renderModulePage, renderIndex, renderInventory, rebucketLibraryImpls
}

-- ── doc ───────────────────────────────────────────────────────────────────
-- The `doc` arm: read the target file, parse
-- (capturing decl positions + comments), typecheck a desugared copy through the
-- single-file path for inferred schemes, extract PUBLIC-decl doc entries, and
-- print Markdown to stdout.  Prelude sources (runtime.mdk/core.mdk) come from
-- MEDAKA_ROOT for scheme inference, exactly as check/run/test do.
--
-- A second mode is gated on `--out DIR`: one or more module positionals become
-- a small generated library — a page per module (`DIR/<module>.md`), an index
-- (`DIR/index.md`), and a machine-readable inventory (`DIR/inventory.json`).
-- Both modes read the same `docArgSpec` (of `tools/doc.mdk`), so the
-- roster/help/rejection can never drift apart.
export
runDocCmd : List String -> <IO> Unit
runDocCmd argv =
  -- An unknown token must never pass through as the target, and
  -- `--json`/`--types`/`--release` (§5c: "accepted and silently ignored") are
  -- unknown to `doc` and rejected as such.
  let a = requireArgs docArgSpec argv
  match flagValue "--out" a
    Some dir => runDocLibraryTargets dir a.positionals
    None => runDocTargets a.positionals

-- §5f: `medaka doc <a> <b>` would otherwise render <a> and silently ignore every
-- later positional at exit 0.  `doc` is single-file, so a second target is a
-- usage error — mirrors `check`'s own extra-positional arm.
runDocTargets : List String -> <IO> Unit
runDocTargets [] = dieMsg "usage: medaka doc <file.mdk>"
runDocTargets (_ :: _ :: _) =
  dieMsg "usage: medaka doc <file.mdk> (doc takes exactly one file)"
runDocTargets (target :: _) =
  let root = installedRoot ()
  let stdlibDir = root ++ "/stdlib"
  carryVerbProfile dieMsg None stdlibDir target
  let roots = targetSearchRoots stdlibDir target
  let r = do
    prelude <- readPreludeSources stdlibDir
    let _ = seedCheckPrelude prelude
    tsrc <- readKeptTarget "doc" target
    let _ =
      orExit
        (mapErr
          (entryParseErrorText stdlibDir tsrc target roots)
          (parseResult tsrc))
    Ok
      (putStr (runDoc prelude.pnRuntimeSrc prelude.pnCoreSrc tsrc target roots))
  match r
    Err msg => dieMsg msg
    Ok v => v

-- ── doc: library mode (S-doc-library-mode) ──────────────────────────────────
-- `medaka doc --out DIR <file.mdk> [<file.mdk> ...]`: read + doc every target,
-- write one page per module, one index, one inventory.
runDocLibraryTargets : String -> List String -> <IO> Unit
runDocLibraryTargets _ [] =
  dieMsg "usage: medaka doc --out DIR <file.mdk> [<file.mdk> ...]"
runDocLibraryTargets outDir targets =
  let root = installedRoot ()
  let stdlibDir = root ++ "/stdlib"
  let r = do
    prelude <- readPreludeSources stdlibDir
    let _ = seedCheckPrelude prelude
    _ <- mapErr (pathFailure "medaka doc: --out" outDir) (ensureOutDir outDir)
    -- A `*_test.mdk` sibling holds a module's tests, not library surface, so
    -- the library reference has no page for it ([P-TEST-SIBLING]).
    mds <- collectModuleDocs
      prelude.pnRuntimeSrc
      prelude.pnCoreSrc
      stdlibDir
      (filter (t => not (endsWith testFileSuffix t)) targets)
    -- `rebucketLibraryImpls` runs at the `List ModuleDoc` level, after
    -- every module is computed and before ANY output is written, so the
    -- pages, the index and the inventory all read the same (already
    -- re-filed) entry lists — an impl cannot be on one page and indexed
    -- under another.
    --
    -- `targets` arrives in whatever order the shell/CLI handed it
    -- (`stdlib/*.mdk` glob expansion), which is locale-dependent —
    -- collation of `.` vs `_` differs across LC_COLLATE settings, so
    -- e.g. `net.mdk`/`net_async.mdk` can swap places between machines.
    -- Sort by module name here so index.md/inventory.json are
    -- byte-identical regardless of invocation order.
    Ok (writeLibraryOutputs outDir (rebucketLibraryImpls (sortOn mdName mds)))
  match r
    Err msg => dieMsg msg
    Ok v => v

-- `EEXIST` is success only when the path is a directory, links followed; the host's text stands otherwise.
ensureOutDir : String -> <FileRead, FileWrite> Result String Unit
ensureOutDir d = match makeDir d
  Ok _ => Ok ()
  Err e => if errCode e == "EEXIST" && isDir d == Ok True then Ok () else Err e

-- Read + doc every kept target, each under its own project's profile,
-- short-circuiting on the first read failure.
collectModuleDocs : String ->
  String ->
  String ->
  List String ->
  <IO> Result String (List ModuleDoc)
collectModuleDocs rsrc csrc stdlibDir xs0 = go xs0
  where
    go [] = Ok []
    go (target :: rest) = do
      tsrc <- readKeptTarget "doc" target
      match docParseError target tsrc
        Some msg => Err msg
        None =>
          carryVerbProfile dieMsg None stdlibDir target
          let roots = targetSearchRoots stdlibDir target
          let md = computeModuleDoc rsrc csrc tsrc target roots
          map (md :: _) (go rest)

-- A library page is named for its module's DERIVED name (`mdName`: a stdlib
-- module's import id, otherwise the basename minus `.mdk`), so two non-stdlib
-- targets in different directories that share a basename claim one page, one
-- index link and one name in `inventory.json`.  They are refused before anything
-- is written.
checkDistinctModuleNames : List ModuleDoc -> <IO> Unit
checkDistinctModuleNames mds = checkDistinctGo mds []

checkDistinctGo : List ModuleDoc -> List String -> <IO> Unit
checkDistinctGo [] _ = ()
checkDistinctGo (md :: rest) seen =
  let n = mdName md
  -- Bound: `seen` gets one name per `medaka doc` target path on the command line; it is as long as the number of targets typed.
  -- lint-disable-next-line rule-list-as-set
  if contains n seen then
    ePutStrLn
      "medaka doc --out: two targets share the module name `\{n}` and would write the same page `\{n}.md`; rename one"
    stageExit 1
  else
    checkDistinctGo rest (n :: seen)

writeLibraryOutputs : String -> List ModuleDoc -> <IO> Unit
writeLibraryOutputs outDir mds =
  checkDistinctModuleNames mds
  let page = md => ("\{mdName md}.md", renderModulePage md)
  let outputs =
    map
      ((name, text) => (joinPath outDir name, text))
      (map page mds
        ++ [
          ("index.md", renderIndex mds),
          ("inventory.json", renderInventory mds),
        ])
  match placePages outputs
    Ok _ => ()
    Err (path, why) => dieMsg (pathFailure "medaka doc:" path why)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "orExit" false) (mem "seedCheckPrelude" false))))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("support" "util") ((mem "testFileSuffix" false) (mem "endsWith" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "pathFailure" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "placePages" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("args") ((mem "Args" true) (mem "flagValue" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "runDoc" false) (mem "docArgSpec" false) (mem "ModuleDoc" false) (mem "computeModuleDoc" false) (mem "docParseError" false) (mem "mdName" false) (mem "renderModulePage" false) (mem "renderIndex" false) (mem "renderInventory" false) (mem "rebucketLibraryImpls" false))))
(DTypeSig true "runDocCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "docArgSpec")) (EVar "argv"))) (DoExpr (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a")) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EVar "runDocLibraryTargets") (EVar "dir")) (EFieldAccess (EVar "a") "positionals"))) (arm (PCon "None") () (EApp (EVar "runDocTargets") (EFieldAccess (EVar "a") "positionals")))))))
(DTypeSig false "runDocTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocTargets" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk>"))))
(DFunDef false "runDocTargets" ((PCons PWild (PCons PWild PWild))) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk> (doc takes exactly one file)"))))
(DFunDef false "runDocTargets" ((PCons (PVar "target") PWild)) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (ELet false PWild (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (EApp (EVar "parseResult") (EVar "tsrc")))) (EApp (EVar "Ok") (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EApp (EVar "runDoc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "runDocLibraryTargets" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runDocLibraryTargets" (PWild (PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc --out DIR <file.mdk> [<file.mdk> ...]"))))
(DFunDef false "runDocLibraryTargets" ((PVar "outDir") (PVar "targets")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc: --out"))) (EVar "outDir"))) (EApp (EVar "ensureOutDir") (EVar "outDir")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "collectModuleDocs") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "t"))))) (EVar "targets")))) (ELam ((PVar "mds")) (EApp (EVar "Ok") (EApp (EApp (EVar "writeLibraryOutputs") (EVar "outDir")) (EApp (EVar "rebucketLibraryImpls") (EApp (EApp (EVar "sortOn") (EVar "mdName")) (EVar "mds"))))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "ensureOutDir" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "ensureOutDir" ((PVar "d")) (EMatch (EApp (EVar "makeDir") (EVar "d")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST"))) (EBinOp "==" (EApp (EVar "isDir") (EVar "d")) (EApp (EVar "Ok") (EVar "True")))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EVar "e"))))))
(DTypeSig false "collectModuleDocs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ModuleDoc")))))))))
(DFunDef false "collectModuleDocs" ((PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "target") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (EMatch (EApp (EApp (EVar "docParseError") (EVar "target")) (EVar "tsrc")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "md") (EApp (EApp (EApp (EApp (EApp (EVar "computeModuleDoc") (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "md") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkDistinctModuleNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "checkDistinctModuleNames" ((PVar "mds")) (EApp (EApp (EVar "checkDistinctGo") (EVar "mds")) (EListLit)))
(DTypeSig false "checkDistinctGo" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkDistinctGo" ((PList) PWild) (ELit LUnit))
(DFunDef false "checkDistinctGo" ((PCons (PVar "md") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "mdName") (EVar "md"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "seen")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka doc --out: two targets share the module name `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` and would write the same page `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".md`; rename one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EApp (EApp (EVar "checkDistinctGo") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "seen")))))))
(DTypeSig false "writeLibraryOutputs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeLibraryOutputs" ((PVar "outDir") (PVar "mds")) (EBlock (DoExpr (EApp (EVar "checkDistinctModuleNames") (EVar "mds"))) (DoLet false false (PVar "page") (ELam ((PVar "md")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "mdName") (EVar "md")))) (ELit (LString ".md"))) (EApp (EVar "renderModulePage") (EVar "md"))))) (DoLet false false (PVar "outputs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "text"))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "outDir")) (EVar "name")) (EVar "text")))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "page")) (EVar "mds")) (EListLit (ETuple (ELit (LString "index.md")) (EApp (EVar "renderIndex") (EVar "mds"))) (ETuple (ELit (LString "inventory.json")) (EApp (EVar "renderInventory") (EVar "mds"))))))) (DoExpr (EMatch (EApp (EVar "placePages") (EVar "outputs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PTuple (PVar "path") (PVar "why"))) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc:"))) (EVar "path")) (EVar "why"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "orExit" false) (mem "seedCheckPrelude" false))))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("support" "util") ((mem "testFileSuffix" false) (mem "endsWith" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "pathFailure" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "placePages" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("args") ((mem "Args" true) (mem "flagValue" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "runDoc" false) (mem "docArgSpec" false) (mem "ModuleDoc" false) (mem "computeModuleDoc" false) (mem "docParseError" false) (mem "mdName" false) (mem "renderModulePage" false) (mem "renderIndex" false) (mem "renderInventory" false) (mem "rebucketLibraryImpls" false))))
(DTypeSig true "runDocCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "docArgSpec")) (EVar "argv"))) (DoExpr (EMatch (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a")) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EVar "runDocLibraryTargets") (EVar "dir")) (EFieldAccess (EVar "a") "positionals"))) (arm (PCon "None") () (EApp (EVar "runDocTargets") (EFieldAccess (EVar "a") "positionals")))))))
(DTypeSig false "runDocTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocTargets" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk>"))))
(DFunDef false "runDocTargets" ((PCons PWild (PCons PWild PWild))) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk> (doc takes exactly one file)"))))
(DFunDef false "runDocTargets" ((PCons (PVar "target") PWild)) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (ELet false PWild (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (EApp (EVar "parseResult") (EVar "tsrc")))) (EApp (EVar "Ok") (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EApp (EVar "runDoc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "runDocLibraryTargets" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runDocLibraryTargets" (PWild (PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc --out DIR <file.mdk> [<file.mdk> ...]"))))
(DFunDef false "runDocLibraryTargets" ((PVar "outDir") (PVar "targets")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc: --out"))) (EVar "outDir"))) (EApp (EVar "ensureOutDir") (EVar "outDir")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "collectModuleDocs") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "t"))))) (EVar "targets")))) (ELam ((PVar "mds")) (EApp (EVar "Ok") (EApp (EApp (EVar "writeLibraryOutputs") (EVar "outDir")) (EApp (EVar "rebucketLibraryImpls") (EApp (EApp (EVar "sortOn") (EVar "mdName")) (EVar "mds"))))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "ensureOutDir" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "ensureOutDir" ((PVar "d")) (EMatch (EApp (EVar "makeDir") (EVar "d")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST"))) (EBinOp "==" (EApp (EVar "isDir") (EVar "d")) (EApp (EVar "Ok") (EVar "True")))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EVar "e"))))))
(DTypeSig false "collectModuleDocs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "ModuleDoc")))))))))
(DFunDef false "collectModuleDocs" ((PVar "rsrc") (PVar "csrc") (PVar "stdlibDir") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "target") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (EMatch (EApp (EApp (EVar "docParseError") (EVar "target")) (EVar "tsrc")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "md") (EApp (EApp (EApp (EApp (EApp (EVar "computeModuleDoc") (EVar "rsrc")) (EVar "csrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "md") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkDistinctModuleNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "checkDistinctModuleNames" ((PVar "mds")) (EApp (EApp (EVar "checkDistinctGo") (EVar "mds")) (EListLit)))
(DTypeSig false "checkDistinctGo" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "checkDistinctGo" ((PList) PWild) (ELit LUnit))
(DFunDef false "checkDistinctGo" ((PCons (PVar "md") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "mdName") (EVar "md"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "seen")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka doc --out: two targets share the module name `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` and would write the same page `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ".md`; rename one"))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))) (EApp (EApp (EVar "checkDistinctGo") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "seen")))))))
(DTypeSig false "writeLibraryOutputs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ModuleDoc")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "writeLibraryOutputs" ((PVar "outDir") (PVar "mds")) (EBlock (DoExpr (EApp (EVar "checkDistinctModuleNames") (EVar "mds"))) (DoLet false false (PVar "page") (ELam ((PVar "md")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "mdName") (EVar "md")))) (ELit (LString ".md"))) (EApp (EVar "renderModulePage") (EVar "md"))))) (DoLet false false (PVar "outputs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "text"))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "outDir")) (EVar "name")) (EVar "text")))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "page")) (EVar "mds")) (EListLit (ETuple (ELit (LString "index.md")) (EApp (EVar "renderIndex") (EVar "mds"))) (ETuple (ELit (LString "inventory.json")) (EApp (EVar "renderInventory") (EVar "mds"))))))) (DoExpr (EMatch (EApp (EVar "placePages") (EVar "outputs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PTuple (PVar "path") (PVar "why"))) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc:"))) (EVar "path")) (EVar "why"))))))))
