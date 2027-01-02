# META
source_lines=256
stages=DESUGAR,MARK
# SOURCE
-- `medaka doc`: one file rendered to stdout, or a library written as pages, an index and
-- an inventory.  The extraction and the rendering are `tools/doc.mdk`.

import driver.cli_args.{requireArgs}
import driver.cli_diagnostics.{dieMsg, orExit, seedCheckPrelude}
import fs.{errCode, isDir, walkFiles}
import map as M
import string as Str
import driver.install_root.{installedRoot}
import driver.prelude_sources.{readPreludeSources}
import support.util.{testFileSuffix, endsWith, contains}
import support.stage_count.{stageExit}
import support.path.{joinPath, pathFailure, stripMdk}
import support.replace_file.{placePages}
import list.{findIndex, findMap, sortOn, unique, zipWith}
import driver.profile_select.{carryVerbProfile}
import args.{Args(..), flag, flagValue}
import frontend.parser.{parseResult}
import driver.source_read.{readKeptTarget}
import driver.search_roots.{targetSearchRoots}
import driver.front_gate.{entryParseErrorText}
import tools.doc_names.{NameFault(..), faultText, namesEverywhere, pageFaults}
import tools.doc.{
  runDoc, docArgSpec, ModuleDoc, computeModuleDoc, docParseError, mdName,
  renderLibrary, implPageNames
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
  match (flagValue "--out" a, flag "--check" a, flagValue "--except" a)
    (Some _, True, _) => dieMsg "medaka doc: --check writes nothing; drop --out"
    (_, False, Some _) => dieMsg "medaka doc: --except is for --check"
    (_, True, except) => runDocCheck except a.positionals
    (Some dir, _, _) => runDocLibraryTargets dir a.positionals
    _ => runDocTargets a.positionals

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
    -- `targets` arrives in whatever order the shell/CLI handed it
    -- (`stdlib/*.mdk` glob expansion), which is locale-dependent —
    -- collation of `.` vs `_` differs across LC_COLLATE settings, so
    -- e.g. `net.mdk`/`net_async.mdk` can swap places between machines.
    -- Sort by module name here so index.md/inventory.json are
    -- byte-identical regardless of invocation order.
    Ok (writeLibraryOutputs outDir (sortOn mdName mds))
  match r
    Err msg => dieMsg msg
    Ok v => v

-- ── doc: the check of a page's names ────────────────────────────────────────
-- `medaka doc --check <file.mdk> ...`, over the pages `--out` would write.  Each
-- fault names the first line of the source that writes the span.
runDocCheck : Option String -> List String -> <IO> Unit
runDocCheck _ [] =
  dieMsg "usage: medaka doc --check [--except FILE] <file.mdk> [<file.mdk> ...]"
runDocCheck except targets =
  let stdlibDir = installedRoot () ++ "/stdlib"
  let asked = filter (t => not (endsWith testFileSuffix t)) targets
  let prelude = map (joinPath stdlibDir) ["core.mdk", "runtime.mdk"]
  let r = do
    excused <- excusedSpans except
    modules <- libraryModules stdlibDir
    sources <- readPreludeSources stdlibDir
    let _ = seedCheckPrelude sources
    let docsOf =
      collectModuleDocs sources.pnRuntimeSrc sources.pnCoreSrc stdlibDir
    asPrelude <- docsOf prelude
    docs <- docsOf asked
    let preludeNames = map mdName asPrelude
    -- An impl is on the page of its type's module, which may not be asked for.
    let holds name = elem name modules && not (elem name (map mdName docs))
    let holders =
      filter
        (name => holds name && not (elem name preludeNames))
        (unique (flatMap implPageNames docs))
    let holderPaths = map (name => joinPath stdlibDir "\{name}.mdk") holders
    holderDocs <- docsOf holderPaths
    let others = filter (md => not (elem (mdName md) preludeNames)) docs
    let pages = M.fromList (renderLibrary (asPrelude ++ others ++ holderDocs))
    let pageOf md = M.getOr "" "\{mdName md}.md" pages
    let everywhere = namesEverywhere modules (map pageOf asPrelude)
    let excusedOf md = M.getOr [] (mdName md) excused
    let texts =
      map (path => (path, resultOr "" (readKeptTarget "doc" path))) asked
    let faultsOf md writers =
      map
        (fault => "\{writtenAt fault writers}: \{faultText fault}")
        (pageFaults everywhere (excusedOf md) (pageOf md))
    -- The impls of a page come from other modules, so each text may be the writer.
    let ofAsked = zipWith (md text => faultsOf md (text :: texts)) docs texts
    let ofHolders = map (md => faultsOf md texts) holderDocs
    Ok (unique (flat (ofAsked ++ ofHolders)))
  match r
    Err msg => dieMsg msg
    Ok [] => ()
    Ok faults =>
      each ePutStrLn faults
      stageExit 1

-- The first line of the [sources] with the fault's span, as `path:line`.
writtenAt : NameFault -> List (String, String) -> String
writtenAt fault sources =
  let spanLine source =
    findIndex (Str.contains "`\{fault.written}`") (Str.lines source)
  let place (path, source) = map (i => "\{path}:\{i + 1}") (spanLine source)
  optionOr "medaka doc" (findMap place sources)

-- The modules of the library at [stdlibDir], by name.
libraryModules : String -> <FileRead> Result String (List String)
libraryModules stdlibDir = match walkFiles stdlibDir
  Err e => Err (pathFailure "medaka doc:" stdlibDir (display e))
  Ok paths =>
    Ok
      (filterMap
        (path =>
          if endsWith ".mdk" path && not (endsWith testFileSuffix path) then
            map
              (rel => Str.replaceAll "/" "." (stripMdk rel))
              (Str.stripPrefix (stdlibDir ++ "/") path)
          else
            None)
        paths)

-- The spans the exceptions file excuses, by module.
excusedSpans : Option String ->
  <FileRead> Result String (M.Map String (List String))
excusedSpans None = Ok M.empty
excusedSpans (Some path) = match readFile path
  Err e => Err (pathFailure "medaka doc: --except" path e)
  Ok text =>
    let rows =
      filterMap
        (line => match Str.split "\t" line
          moduleName :: span :: _ if not (Str.startsWith "#" line) =>
            Some (moduleName, [span])
          _ => None)
        (Str.lines text)
    Ok (M.fromListWith (++) rows)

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
  let outputs =
    map ((name, text) => (joinPath outDir name, text)) (renderLibrary mds)
  match placePages outputs
    Ok _ => ()
    Err (path, why) => dieMsg (pathFailure "medaka doc:" path why)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "orExit" false) (mem "seedCheckPrelude" false))))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false) (mem "walkFiles" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("support" "util") ((mem "testFileSuffix" false) (mem "endsWith" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "pathFailure" false) (mem "stripMdk" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "placePages" false))))
(DUse false (UseGroup ("list") ((mem "findIndex" false) (mem "findMap" false) (mem "sortOn" false) (mem "unique" false) (mem "zipWith" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("args") ((mem "Args" true) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("tools" "doc_names") ((mem "NameFault" true) (mem "faultText" false) (mem "namesEverywhere" false) (mem "pageFaults" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "runDoc" false) (mem "docArgSpec" false) (mem "ModuleDoc" false) (mem "computeModuleDoc" false) (mem "docParseError" false) (mem "mdName" false) (mem "renderLibrary" false) (mem "implPageNames" false))))
(DTypeSig true "runDocCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "docArgSpec")) (EVar "argv"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--check"))) (EVar "a")) (EApp (EApp (EVar "flagValue") (ELit (LString "--except"))) (EVar "a"))) (arm (PTuple (PCon "Some" PWild) (PCon "True") PWild) () (EApp (EVar "dieMsg") (ELit (LString "medaka doc: --check writes nothing; drop --out")))) (arm (PTuple PWild (PCon "False") (PCon "Some" PWild)) () (EApp (EVar "dieMsg") (ELit (LString "medaka doc: --except is for --check")))) (arm (PTuple PWild (PCon "True") (PVar "except")) () (EApp (EApp (EVar "runDocCheck") (EVar "except")) (EFieldAccess (EVar "a") "positionals"))) (arm (PTuple (PCon "Some" (PVar "dir")) PWild PWild) () (EApp (EApp (EVar "runDocLibraryTargets") (EVar "dir")) (EFieldAccess (EVar "a") "positionals"))) (arm PWild () (EApp (EVar "runDocTargets") (EFieldAccess (EVar "a") "positionals")))))))
(DTypeSig false "runDocTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocTargets" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk>"))))
(DFunDef false "runDocTargets" ((PCons PWild (PCons PWild PWild))) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk> (doc takes exactly one file)"))))
(DFunDef false "runDocTargets" ((PCons (PVar "target") PWild)) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (ELet false PWild (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (EApp (EVar "parseResult") (EVar "tsrc")))) (EApp (EVar "Ok") (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EApp (EVar "runDoc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "runDocLibraryTargets" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runDocLibraryTargets" (PWild (PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc --out DIR <file.mdk> [<file.mdk> ...]"))))
(DFunDef false "runDocLibraryTargets" ((PVar "outDir") (PVar "targets")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc: --out"))) (EVar "outDir"))) (EApp (EVar "ensureOutDir") (EVar "outDir")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "collectModuleDocs") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "t"))))) (EVar "targets")))) (ELam ((PVar "mds")) (EApp (EVar "Ok") (EApp (EApp (EVar "writeLibraryOutputs") (EVar "outDir")) (EApp (EApp (EVar "sortOn") (EVar "mdName")) (EVar "mds")))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "runDocCheck" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runDocCheck" (PWild (PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc --check [--except FILE] <file.mdk> [<file.mdk> ...]"))))
(DFunDef false "runDocCheck" ((PVar "except") (PVar "targets")) (EBlock (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EApp (EVar "installedRoot") (ELit LUnit)) (ELit (LString "/stdlib")))) (DoLet false false (PVar "asked") (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "t"))))) (EVar "targets"))) (DoLet false false (PVar "prelude") (EApp (EApp (EVar "map") (EApp (EVar "joinPath") (EVar "stdlibDir"))) (EListLit (ELit (LString "core.mdk")) (ELit (LString "runtime.mdk"))))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "excusedSpans") (EVar "except"))) (ELam ((PVar "excused")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "libraryModules") (EVar "stdlibDir"))) (ELam ((PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "sources")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "sources")) (ELet false (PVar "docsOf") (EApp (EApp (EApp (EVar "collectModuleDocs") (EFieldAccess (EVar "sources") "pnRuntimeSrc")) (EFieldAccess (EVar "sources") "pnCoreSrc")) (EVar "stdlibDir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "docsOf") (EVar "prelude"))) (ELam ((PVar "asPrelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "docsOf") (EVar "asked"))) (ELam ((PVar "docs")) (ELet false (PVar "preludeNames") (EApp (EApp (EVar "map") (EVar "mdName")) (EVar "asPrelude")) (ELet false (PVar "holds") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "name")) (EVar "modules")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EApp (EApp (EVar "map") (EVar "mdName")) (EVar "docs")))))) (ELet false (PVar "holders") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "holds") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EVar "preludeNames")))))) (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (EVar "implPageNames")) (EVar "docs")))) (ELet false (PVar "holderPaths") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdk")))))) (EVar "holders")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "docsOf") (EVar "holderPaths"))) (ELam ((PVar "holderDocs")) (ELet false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "md")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EVar "mdName") (EVar "md"))) (EVar "preludeNames"))))) (EVar "docs")) (ELet false (PVar "pages") (EApp (EVar "M.fromList") (EApp (EVar "renderLibrary") (EBinOp "++" (EBinOp "++" (EVar "asPrelude") (EVar "others")) (EVar "holderDocs")))) (ELet false (PVar "pageOf") (ELam ((PVar "md")) (EApp (EApp (EApp (EVar "M.getOr") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "mdName") (EVar "md")))) (ELit (LString ".md")))) (EVar "pages"))) (ELet false (PVar "everywhere") (EApp (EApp (EVar "namesEverywhere") (EVar "modules")) (EApp (EApp (EVar "map") (EVar "pageOf")) (EVar "asPrelude"))) (ELet false (PVar "excusedOf") (ELam ((PVar "md")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EApp (EVar "mdName") (EVar "md"))) (EVar "excused"))) (ELet false (PVar "texts") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "path")))))) (EVar "asked")) (ELet false (PVar "faultsOf") (ELam ((PVar "md")) (ELam ((PVar "writers")) (EApp (EApp (EVar "map") (ELam ((PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "writtenAt") (EVar "fault")) (EVar "writers")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "faultText") (EVar "fault")))) (ELit (LString ""))))) (EApp (EApp (EApp (EVar "pageFaults") (EVar "everywhere")) (EApp (EVar "excusedOf") (EVar "md"))) (EApp (EVar "pageOf") (EVar "md")))))) (ELet false (PVar "ofAsked") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "md") (PVar "text")) (EApp (EApp (EVar "faultsOf") (EVar "md")) (EBinOp "::" (EVar "text") (EVar "texts"))))) (EVar "docs")) (EVar "texts")) (ELet false (PVar "ofHolders") (EApp (EApp (EVar "map") (ELam ((PVar "md")) (EApp (EApp (EVar "faultsOf") (EVar "md")) (EVar "texts")))) (EVar "holderDocs")) (EApp (EVar "Ok") (EApp (EVar "unique") (EApp (EVar "flat") (EBinOp "++" (EVar "ofAsked") (EVar "ofHolders"))))))))))))))))))))))))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PList)) () (ELit LUnit)) (arm (PCon "Ok" (PVar "faults")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EVar "faults"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "writtenAt" (TyFun (TyCon "NameFault") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "writtenAt" ((PVar "fault") (PVar "sources")) (EBlock (DoLet false true (PVar "spanLine") (ELam ((PVar "source")) (EApp (EApp (EVar "findIndex") (EApp (EVar "Str.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "written"))) (ELit (LString "`"))))) (EApp (EVar "Str.lines") (EVar "source"))))) (DoLet false true (PVar "place") (ELam ((PTuple (PVar "path") (PVar "source"))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LString ""))))) (EApp (EVar "spanLine") (EVar "source"))))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LString "medaka doc"))) (EApp (EApp (EVar "findMap") (EVar "place")) (EVar "sources"))))))
(DTypeSig false "libraryModules" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "libraryModules" ((PVar "stdlibDir")) (EMatch (EApp (EVar "walkFiles") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc:"))) (EVar "stdlibDir")) (EApp (EVar "display") (EVar "e"))))) (arm (PCon "Ok" (PVar "paths")) () (EApp (EVar "Ok") (EApp (EApp (EVar "filterMap") (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "path")))) (EApp (EApp (EVar "map") (ELam ((PVar "rel")) (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "/"))) (ELit (LString "."))) (EApp (EVar "stripMdk") (EVar "rel"))))) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EVar "stdlibDir") (ELit (LString "/")))) (EVar "path"))) (EVar "None")))) (EVar "paths"))))))
(DTypeSig false "excusedSpans" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "excusedSpans" ((PCon "None")) (EApp (EVar "Ok") (EVar "M.empty")))
(DFunDef false "excusedSpans" ((PCon "Some" (PVar "path"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc: --except"))) (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterMap") (ELam ((PVar "line")) (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "\t"))) (EVar "line")) (arm (PCons (PVar "moduleName") (PCons (PVar "span") PWild)) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "Str.startsWith") (ELit (LString "#"))) (EVar "line"))))) (EApp (EVar "Some") (ETuple (EVar "moduleName") (EListLit (EVar "span"))))) (arm PWild () (EVar "None"))))) (EApp (EVar "Str.lines") (EVar "text")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "rows"))))))))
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
(DFunDef false "writeLibraryOutputs" ((PVar "outDir") (PVar "mds")) (EBlock (DoExpr (EApp (EVar "checkDistinctModuleNames") (EVar "mds"))) (DoLet false false (PVar "outputs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "text"))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "outDir")) (EVar "name")) (EVar "text")))) (EApp (EVar "renderLibrary") (EVar "mds")))) (DoExpr (EMatch (EApp (EVar "placePages") (EVar "outputs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PTuple (PVar "path") (PVar "why"))) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc:"))) (EVar "path")) (EVar "why"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "dieMsg" false) (mem "orExit" false) (mem "seedCheckPrelude" false))))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false) (mem "walkFiles" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("support" "util") ((mem "testFileSuffix" false) (mem "endsWith" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "pathFailure" false) (mem "stripMdk" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "placePages" false))))
(DUse false (UseGroup ("list") ((mem "findIndex" false) (mem "findMap" false) (mem "sortOn" false) (mem "unique" false) (mem "zipWith" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryVerbProfile" false))))
(DUse false (UseGroup ("args") ((mem "Args" true) (mem "flag" false) (mem "flagValue" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "readKeptTarget" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "entryParseErrorText" false))))
(DUse false (UseGroup ("tools" "doc_names") ((mem "NameFault" true) (mem "faultText" false) (mem "namesEverywhere" false) (mem "pageFaults" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "runDoc" false) (mem "docArgSpec" false) (mem "ModuleDoc" false) (mem "computeModuleDoc" false) (mem "docParseError" false) (mem "mdName" false) (mem "renderLibrary" false) (mem "implPageNames" false))))
(DTypeSig true "runDocCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "docArgSpec")) (EVar "argv"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "flagValue") (ELit (LString "--out"))) (EVar "a")) (EApp (EApp (EVar "flag") (ELit (LString "--check"))) (EVar "a")) (EApp (EApp (EVar "flagValue") (ELit (LString "--except"))) (EVar "a"))) (arm (PTuple (PCon "Some" PWild) (PCon "True") PWild) () (EApp (EVar "dieMsg") (ELit (LString "medaka doc: --check writes nothing; drop --out")))) (arm (PTuple PWild (PCon "False") (PCon "Some" PWild)) () (EApp (EVar "dieMsg") (ELit (LString "medaka doc: --except is for --check")))) (arm (PTuple PWild (PCon "True") (PVar "except")) () (EApp (EApp (EVar "runDocCheck") (EVar "except")) (EFieldAccess (EVar "a") "positionals"))) (arm (PTuple (PCon "Some" (PVar "dir")) PWild PWild) () (EApp (EApp (EVar "runDocLibraryTargets") (EVar "dir")) (EFieldAccess (EVar "a") "positionals"))) (arm PWild () (EApp (EVar "runDocTargets") (EFieldAccess (EVar "a") "positionals")))))))
(DTypeSig false "runDocTargets" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocTargets" ((PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk>"))))
(DFunDef false "runDocTargets" ((PCons PWild (PCons PWild PWild))) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc <file.mdk> (doc takes exactly one file)"))))
(DFunDef false "runDocTargets" ((PCons (PVar "target") PWild)) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "carryVerbProfile") (EVar "dieMsg")) (EVar "None")) (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "target"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "target"))) (ELam ((PVar "tsrc")) (ELet false PWild (EApp (EVar "orExit") (EApp (EApp (EVar "mapErr") (EApp (EApp (EApp (EApp (EVar "entryParseErrorText") (EVar "stdlibDir")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))) (EApp (EVar "parseResult") (EVar "tsrc")))) (EApp (EVar "Ok") (EApp (EVar "putStr") (EApp (EApp (EApp (EApp (EApp (EVar "runDoc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "tsrc")) (EVar "target")) (EVar "roots"))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "runDocLibraryTargets" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runDocLibraryTargets" (PWild (PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc --out DIR <file.mdk> [<file.mdk> ...]"))))
(DFunDef false "runDocLibraryTargets" ((PVar "outDir") (PVar "targets")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "prelude")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "prelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc: --out"))) (EVar "outDir"))) (EApp (EVar "ensureOutDir") (EVar "outDir")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "collectModuleDocs") (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc")) (EVar "stdlibDir")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "t"))))) (EVar "targets")))) (ELam ((PVar "mds")) (EApp (EVar "Ok") (EApp (EApp (EVar "writeLibraryOutputs") (EVar "outDir")) (EApp (EApp (EVar "sortOn") (EVar "mdName")) (EVar "mds")))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PVar "v")) () (EVar "v"))))))
(DTypeSig false "runDocCheck" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "runDocCheck" (PWild (PList)) (EApp (EVar "dieMsg") (ELit (LString "usage: medaka doc --check [--except FILE] <file.mdk> [<file.mdk> ...]"))))
(DFunDef false "runDocCheck" ((PVar "except") (PVar "targets")) (EBlock (DoLet false false (PVar "stdlibDir") (EBinOp "++" (EApp (EVar "installedRoot") (ELit LUnit)) (ELit (LString "/stdlib")))) (DoLet false false (PVar "asked") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "t"))))) (EVar "targets"))) (DoLet false false (PVar "prelude") (EApp (EApp (EMethodRef "map") (EApp (EVar "joinPath") (EVar "stdlibDir"))) (EListLit (ELit (LString "core.mdk")) (ELit (LString "runtime.mdk"))))) (DoLet false false (PVar "r") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "excusedSpans") (EVar "except"))) (ELam ((PVar "excused")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "libraryModules") (EVar "stdlibDir"))) (ELam ((PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EVar "stdlibDir"))) (ELam ((PVar "sources")) (ELet false PWild (EApp (EVar "seedCheckPrelude") (EVar "sources")) (ELet false (PVar "docsOf") (EApp (EApp (EApp (EVar "collectModuleDocs") (EFieldAccess (EVar "sources") "pnRuntimeSrc")) (EFieldAccess (EVar "sources") "pnCoreSrc")) (EVar "stdlibDir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "docsOf") (EVar "prelude"))) (ELam ((PVar "asPrelude")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "docsOf") (EVar "asked"))) (ELam ((PVar "docs")) (ELet false (PVar "preludeNames") (EApp (EApp (EMethodRef "map") (EVar "mdName")) (EVar "asPrelude")) (ELet false (PVar "holds") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "modules")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "mdName")) (EVar "docs")))))) (ELet false (PVar "holders") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "holds") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "preludeNames")))))) (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (EVar "implPageNames")) (EVar "docs")))) (ELet false (PVar "holderPaths") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EVar "joinPath") (EVar "stdlibDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdk")))))) (EVar "holders")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "docsOf") (EVar "holderPaths"))) (ELam ((PVar "holderDocs")) (ELet false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "md")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EVar "mdName") (EVar "md"))) (EVar "preludeNames"))))) (EVar "docs")) (ELet false (PVar "pages") (EApp (EVar "M.fromList") (EApp (EVar "renderLibrary") (EBinOp "++" (EBinOp "++" (EVar "asPrelude") (EVar "others")) (EVar "holderDocs")))) (ELet false (PVar "pageOf") (ELam ((PVar "md")) (EApp (EApp (EApp (EVar "M.getOr") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "mdName") (EVar "md")))) (ELit (LString ".md")))) (EVar "pages"))) (ELet false (PVar "everywhere") (EApp (EApp (EVar "namesEverywhere") (EVar "modules")) (EApp (EApp (EMethodRef "map") (EVar "pageOf")) (EVar "asPrelude"))) (ELet false (PVar "excusedOf") (ELam ((PVar "md")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EApp (EVar "mdName") (EVar "md"))) (EVar "excused"))) (ELet false (PVar "texts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EApp (EVar "readKeptTarget") (ELit (LString "doc"))) (EVar "path")))))) (EVar "asked")) (ELet false (PVar "faultsOf") (ELam ((PVar "md")) (ELam ((PVar "writers")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "writtenAt") (EVar "fault")) (EVar "writers")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "faultText") (EVar "fault")))) (ELit (LString ""))))) (EApp (EApp (EApp (EVar "pageFaults") (EVar "everywhere")) (EApp (EVar "excusedOf") (EVar "md"))) (EApp (EVar "pageOf") (EVar "md")))))) (ELet false (PVar "ofAsked") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "md") (PVar "text")) (EApp (EApp (EVar "faultsOf") (EVar "md")) (EBinOp "::" (EVar "text") (EVar "texts"))))) (EVar "docs")) (EVar "texts")) (ELet false (PVar "ofHolders") (EApp (EApp (EMethodRef "map") (ELam ((PVar "md")) (EApp (EApp (EVar "faultsOf") (EVar "md")) (EVar "texts")))) (EVar "holderDocs")) (EApp (EVar "Ok") (EApp (EVar "unique") (EApp (EDictApp "flat") (EBinOp "++" (EVar "ofAsked") (EVar "ofHolders"))))))))))))))))))))))))))))))))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "dieMsg") (EVar "msg"))) (arm (PCon "Ok" (PList)) () (ELit LUnit)) (arm (PCon "Ok" (PVar "faults")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EVar "faults"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "writtenAt" (TyFun (TyCon "NameFault") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "writtenAt" ((PVar "fault") (PVar "sources")) (EBlock (DoLet false true (PVar "spanLine") (ELam ((PVar "source")) (EApp (EApp (EVar "findIndex") (EApp (EVar "Str.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "written"))) (ELit (LString "`"))))) (EApp (EVar "Str.lines") (EVar "source"))))) (DoLet false true (PVar "place") (ELam ((PTuple (PVar "path") (PVar "source"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LString ""))))) (EApp (EVar "spanLine") (EVar "source"))))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LString "medaka doc"))) (EApp (EApp (EVar "findMap") (EVar "place")) (EVar "sources"))))))
(DTypeSig false "libraryModules" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "libraryModules" ((PVar "stdlibDir")) (EMatch (EApp (EVar "walkFiles") (EVar "stdlibDir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc:"))) (EVar "stdlibDir")) (EApp (EMethodRef "display") (EVar "e"))))) (arm (PCon "Ok" (PVar "paths")) () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "path")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rel")) (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "/"))) (ELit (LString "."))) (EApp (EVar "stripMdk") (EVar "rel"))))) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EVar "stdlibDir") (ELit (LString "/")))) (EVar "path"))) (EVar "None")))) (EVar "paths"))))))
(DTypeSig false "excusedSpans" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "excusedSpans" ((PCon "None")) (EApp (EVar "Ok") (EVar "M.empty")))
(DFunDef false "excusedSpans" ((PCon "Some" (PVar "path"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc: --except"))) (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "line")) (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "\t"))) (EVar "line")) (arm (PCons (PVar "moduleName") (PCons (PVar "span") PWild)) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "Str.startsWith") (ELit (LString "#"))) (EVar "line"))))) (EApp (EVar "Some") (ETuple (EVar "moduleName") (EListLit (EVar "span"))))) (arm PWild () (EVar "None"))))) (EApp (EVar "Str.lines") (EVar "text")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "rows"))))))))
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
(DFunDef false "writeLibraryOutputs" ((PVar "outDir") (PVar "mds")) (EBlock (DoExpr (EApp (EVar "checkDistinctModuleNames") (EVar "mds"))) (DoLet false false (PVar "outputs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "text"))) (ETuple (EApp (EApp (EVar "joinPath") (EVar "outDir")) (EVar "name")) (EVar "text")))) (EApp (EVar "renderLibrary") (EVar "mds")))) (DoExpr (EMatch (EApp (EVar "placePages") (EVar "outputs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PTuple (PVar "path") (PVar "why"))) () (EApp (EVar "dieMsg") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka doc:"))) (EVar "path")) (EVar "why"))))))))
