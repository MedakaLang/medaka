# META
source_lines=148
stages=DESUGAR,MARK
# SOURCE
-- One parse, one desugar and one comment scan of a `medaka test` target per process.
--
-- The test verb reads the target's declarations from many sites that each
-- hold only the source text (tsrc): the pre-parse, the `test "…"` and `prop`
-- discovery, the native prop planner and `test --json`.  Threading decls
-- through every one of them would re-sign the whole report/driver surface, so
-- the located parse and its desugaring are memoized here, keyed on the source
-- string, with a single entry (a test run has one target; an `mcp` session
-- replaces the entry when the source changes).  The doctest examples are a
-- pure function of the same source string and are held in a second
-- single-entry slot with the same key discipline.
--
-- Always the LOCATED parse: `parseLocated` primes the loc side-channel from the
-- source it parses, so the result is a pure function of the source string.  The
-- unlocated `parse` is not, which is why this cache can hold user code while
-- `frontend/parse_cache.mdk` is confined to the prelude.

import frontend.ast.{Decl(..), Loc(..), bareDecl}
import frontend.parser.{parse, parseLocatedResult, ParseError}
import frontend.desugar.{desugarStamped}
import frontend.lexer.{collectComments}
import driver.search_roots.{targetSearchRoots, findProjectRootOrSelf}
import driver.module_mint.{canonicalPathId}
import driver.project_manifest.{readDeps}
import driver.package_graph.{entryDirOfRoots}
import tools.doctest.{Example, NotRun, extractExamples, notRunExamples}

-- The file under test: its path, its text, its desugared declarations, the
-- roots its imports resolve against and the id a load gives it (`singleRootId`),
-- which alone tells whether it is the prelude.  [decls] is the caller's own desugaring of
-- [source]: `medaka mcp` builds it from an unlocated parse, so a reader that
-- reports a position reads `targetDesugared` instead.
public export data TestTarget = TestTarget {
  path : String,
  source : String,
  decls : List Decl,
  roots : List String,
  moduleId : String,
}

targetRef : Ref (Option (String, List Decl, Option (String, List Decl)))
targetRef = Ref None

cachedFor : String -> Option (List Decl, Option (String, List Decl))
cachedFor src = do
  (key, decls, ds) <- !targetRef
  if key == src then Some (decls, ds) else None

-- The located parse of `src`, non-panicking; a success is memoized.
export
parseTargetResult : String -> Result ParseError (List Decl)
parseTargetResult src = match cachedFor src
  Some (decls, _) => Ok decls
  None => do
    decls <- parseLocatedResult src
    let _ = targetRef := Some (src, decls, None)
    Ok decls

-- The located decls, panicking on a parse error exactly as `parse` does.
export
targetRaw : String -> List Decl
targetRaw src = match parseTargetResult src
  Ok decls => decls
  Err _ => parse src

-- `targetRaw src` desugared as the module [mid], its binders stamped under no
-- module; computed once.
export
targetDesugared : String -> String -> List Decl
targetDesugared mid src =
  let raw = targetRaw src
  match cachedFor src
    Some (_, Some (held, ds)) if held == mid => ds
    _ =>
      let ds = desugarStamped mid "" raw
      targetRef := Some (src, raw, Some (mid, ds))
      ds

-- Each property of [src] by name, with the line of its `prop` keyword.
export
targetPropLines : String -> List (String, Int)
targetPropLines src = filterMap (propLine << bareDecl) (targetRaw src)

propLine : Decl -> Option (String, Int)
propLine (DProp _ name _ (Loc _ line _ _ _) _) = Some (name, line)
propLine _ = None

-- The target at [path], whose text [source] has parsed, as every verb resolves
-- its imports (`targetSearchRoots`).
export
parsedTarget : String -> String -> String -> <IO> TestTarget
parsedTarget stdlibDir path source =
  targetUnder (targetSearchRoots stdlibDir path) path source

-- `parsedTarget` with the search roots the caller already has.
export
targetUnder : List String -> String -> String -> <IO> TestTarget
targetUnder roots path source =
  let moduleId = singleRootId roots path
  let decls = targetDesugared moduleId source
  TestTarget { path, source, decls, roots, moduleId }

-- The loader-derived id for a single-file test target.  `deps` mirrors
-- the loader's own `readDeps` of the project found from the directory the
-- target's package is found from (`entryDirOfRoots`).
--
-- The id is `canonicalPathId deps roots target`, the key the loader's mint gives
-- this file when a sibling's `import <name>` reaches it: measured from the
-- outermost search root containing it, and the file's own path when its spelling
-- names another module (a stdlib module's name, a dotted name); a file behind a
-- symlinked directory is measured at the target's path as typed, as an import of
-- it is.  So a module that is both a test target and a sibling's import
-- dependency carries one key, whether or not the two files share a directory: the
-- outermost root depends only on the set of roots each file's own
-- `entrySearchRoots` walk reaches, and both walk up to the same `medaka.toml`.
-- The entry of a graph load has the same key (`mintEntry`).
--
-- A `TestTarget` carries it: an id recomputed inline can drift from it silently.
export
singleRootId : List String -> String -> <IO> String
singleRootId roots target =
  let home = entryDirOfRoots roots target
  let deps = readDeps (findProjectRootOrSelf home)
  canonicalPathId deps roots target

examplesRef : Ref (Option (String, (List Example, List NotRun)))
examplesRef = Ref None

-- The examples of [src]'s comments and the lines that only look like one, computed
-- once.
commentExamples : String -> (List Example, List NotRun)
commentExamples src = match !examplesRef
  Some (key, held) if key == src => held
  _ =>
    let comments = collectComments src
    let held = (extractExamples comments, notRunExamples comments)
    examplesRef := Some (src, held)
    held

-- The examples `medaka test` runs of [src].
export
targetExamples : String -> List Example
targetExamples src = fst (commentExamples src)

-- The comment lines of [src] that look like an example and are not run.
export
targetNotRun : String -> List NotRun
targetNotRun src = snd (commentExamples src)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false) (mem "parseLocatedResult" false) (mem "ParseError" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "collectComments" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false) (mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "NotRun" false) (mem "extractExamples" false) (mem "notRunExamples" false))))
(DData Public "TestTarget" () ((variant "TestTarget" (ConNamed (field "path" (TyCon "String")) (field "source" (TyCon "String")) (field "decls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "roots" (TyApp (TyCon "List") (TyCon "String"))) (field "moduleId" (TyCon "String"))))) ())
(DTypeSig false "targetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "targetRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "cachedFor" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "cachedFor" ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "targetRef"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "decls") (PVar "ds")) () (EIf (EBinOp "==" (EVar "key") (EVar "src")) (EApp (EVar "Some") (ETuple (EVar "decls") (EVar "ds"))) (EVar "None")))))))
(DTypeSig true "parseTargetResult" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "parseTargetResult" ((PVar "src")) (EMatch (EApp (EVar "cachedFor") (EVar "src")) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseLocatedResult") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "targetRef")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "decls") (EVar "None")))) (EApp (EVar "Ok") (EVar "decls"))))))))
(DTypeSig true "targetRaw" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "targetRaw" ((PVar "src")) (EMatch (EApp (EVar "parseTargetResult") (EVar "src")) (arm (PCon "Ok" (PVar "decls")) () (EVar "decls")) (arm (PCon "Err" PWild) () (EApp (EVar "parse") (EVar "src")))))
(DTypeSig true "targetDesugared" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "targetDesugared" ((PVar "mid") (PVar "src")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "targetRaw") (EVar "src"))) (DoExpr (EMatch (EApp (EVar "cachedFor") (EVar "src")) (arm (PCon "Some" (PTuple PWild (PCon "Some" (PTuple (PVar "held") (PVar "ds"))))) ((GBool (EBinOp "==" (EVar "held") (EVar "mid")))) (EVar "ds")) (arm PWild () (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (ELit (LString ""))) (EVar "raw"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "targetRef")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "raw") (EApp (EVar "Some") (ETuple (EVar "mid") (EVar "ds"))))))) (DoExpr (EVar "ds"))))))))
(DTypeSig true "targetPropLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "targetPropLines" ((PVar "src")) (EApp (EApp (EVar "filterMap") (EBinOp "<<" (EVar "propLine") (EVar "bareDecl"))) (EApp (EVar "targetRaw") (EVar "src"))))
(DTypeSig false "propLine" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "propLine" ((PCon "DProp" PWild (PVar "name") PWild (PCon "Loc" PWild (PVar "line") PWild PWild PWild) PWild)) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "line"))))
(DFunDef false "propLine" (PWild) (EVar "None"))
(DTypeSig true "parsedTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "TestTarget"))))))
(DFunDef false "parsedTarget" ((PVar "stdlibDir") (PVar "path") (PVar "source")) (EApp (EApp (EApp (EVar "targetUnder") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "path"))) (EVar "path")) (EVar "source")))
(DTypeSig true "targetUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "TestTarget"))))))
(DFunDef false "targetUnder" ((PVar "roots") (PVar "path") (PVar "source")) (EBlock (DoLet false false (PVar "moduleId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "path"))) (DoLet false false (PVar "decls") (EApp (EApp (EVar "targetDesugared") (EVar "moduleId")) (EVar "source"))) (DoExpr (ERecordCreate "TestTarget" ((fa "path" (EVar "path")) (fa "source" (EVar "source")) (fa "decls" (EVar "decls")) (fa "roots" (EVar "roots")) (fa "moduleId" (EVar "moduleId")))))))
(DTypeSig true "singleRootId" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "singleRootId" ((PVar "roots") (PVar "target")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "target"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoExpr (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "target")))))
(DTypeSig false "examplesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyCon "NotRun")))))))
(DFunDef false "examplesRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "commentExamples" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyCon "NotRun")))))
(DFunDef false "commentExamples" ((PVar "src")) (EMatch (EUnOp "!" (EVar "examplesRef")) (arm (PCon "Some" (PTuple (PVar "key") (PVar "held"))) ((GBool (EBinOp "==" (EVar "key") (EVar "src")))) (EVar "held")) (arm PWild () (EBlock (DoLet false false (PVar "comments") (EApp (EVar "collectComments") (EVar "src"))) (DoLet false false (PVar "held") (ETuple (EApp (EVar "extractExamples") (EVar "comments")) (EApp (EVar "notRunExamples") (EVar "comments")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "examplesRef")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "held"))))) (DoExpr (EVar "held"))))))
(DTypeSig true "targetExamples" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Example"))))
(DFunDef false "targetExamples" ((PVar "src")) (EApp (EVar "fst") (EApp (EVar "commentExamples") (EVar "src"))))
(DTypeSig true "targetNotRun" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NotRun"))))
(DFunDef false "targetNotRun" ((PVar "src")) (EApp (EVar "snd") (EApp (EVar "commentExamples") (EVar "src"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false) (mem "parseLocatedResult" false) (mem "ParseError" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "collectComments" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false) (mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "NotRun" false) (mem "extractExamples" false) (mem "notRunExamples" false))))
(DData Public "TestTarget" () ((variant "TestTarget" (ConNamed (field "path" (TyCon "String")) (field "source" (TyCon "String")) (field "decls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "roots" (TyApp (TyCon "List") (TyCon "String"))) (field "moduleId" (TyCon "String"))))) ())
(DTypeSig false "targetRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "targetRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "cachedFor" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "cachedFor" ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "targetRef"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "decls") (PVar "ds")) () (EIf (EBinOp "==" (EVar "key") (EVar "src")) (EApp (EVar "Some") (ETuple (EVar "decls") (EVar "ds"))) (EVar "None")))))))
(DTypeSig true "parseTargetResult" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "parseTargetResult" ((PVar "src")) (EMatch (EApp (EVar "cachedFor") (EVar "src")) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseLocatedResult") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "targetRef")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "decls") (EVar "None")))) (EApp (EVar "Ok") (EVar "decls"))))))))
(DTypeSig true "targetRaw" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "targetRaw" ((PVar "src")) (EMatch (EApp (EVar "parseTargetResult") (EVar "src")) (arm (PCon "Ok" (PVar "decls")) () (EVar "decls")) (arm (PCon "Err" PWild) () (EApp (EVar "parse") (EVar "src")))))
(DTypeSig true "targetDesugared" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "targetDesugared" ((PVar "mid") (PVar "src")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "targetRaw") (EVar "src"))) (DoExpr (EMatch (EApp (EVar "cachedFor") (EVar "src")) (arm (PCon "Some" (PTuple PWild (PCon "Some" (PTuple (PVar "held") (PVar "ds"))))) ((GBool (EBinOp "==" (EVar "held") (EVar "mid")))) (EVar "ds")) (arm PWild () (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EApp (EVar "desugarStamped") (EVar "mid")) (ELit (LString ""))) (EVar "raw"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "targetRef")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "raw") (EApp (EVar "Some") (ETuple (EVar "mid") (EVar "ds"))))))) (DoExpr (EVar "ds"))))))))
(DTypeSig true "targetPropLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "targetPropLines" ((PVar "src")) (EApp (EApp (EMethodRef "filterMap") (EBinOp "<<" (EVar "propLine") (EVar "bareDecl"))) (EApp (EVar "targetRaw") (EVar "src"))))
(DTypeSig false "propLine" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "propLine" ((PCon "DProp" PWild (PVar "name") PWild (PCon "Loc" PWild (PVar "line") PWild PWild PWild) PWild)) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "line"))))
(DFunDef false "propLine" (PWild) (EVar "None"))
(DTypeSig true "parsedTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "TestTarget"))))))
(DFunDef false "parsedTarget" ((PVar "stdlibDir") (PVar "path") (PVar "source")) (EApp (EApp (EApp (EVar "targetUnder") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "path"))) (EVar "path")) (EVar "source")))
(DTypeSig true "targetUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "TestTarget"))))))
(DFunDef false "targetUnder" ((PVar "roots") (PVar "path") (PVar "source")) (EBlock (DoLet false false (PVar "moduleId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "path"))) (DoLet false false (PVar "decls") (EApp (EApp (EVar "targetDesugared") (EVar "moduleId")) (EVar "source"))) (DoExpr (ERecordCreate "TestTarget" ((fa "path" (EVar "path")) (fa "source" (EVar "source")) (fa "decls" (EVar "decls")) (fa "roots" (EVar "roots")) (fa "moduleId" (EVar "moduleId")))))))
(DTypeSig true "singleRootId" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "singleRootId" ((PVar "roots") (PVar "target")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "target"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoExpr (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "target")))))
(DTypeSig false "examplesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyCon "NotRun")))))))
(DFunDef false "examplesRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "commentExamples" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Example")) (TyApp (TyCon "List") (TyCon "NotRun")))))
(DFunDef false "commentExamples" ((PVar "src")) (EMatch (EUnOp "!" (EVar "examplesRef")) (arm (PCon "Some" (PTuple (PVar "key") (PVar "held"))) ((GBool (EBinOp "==" (EVar "key") (EVar "src")))) (EVar "held")) (arm PWild () (EBlock (DoLet false false (PVar "comments") (EApp (EVar "collectComments") (EVar "src"))) (DoLet false false (PVar "held") (ETuple (EApp (EVar "extractExamples") (EVar "comments")) (EApp (EVar "notRunExamples") (EVar "comments")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "examplesRef")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "held"))))) (DoExpr (EVar "held"))))))
(DTypeSig true "targetExamples" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Example"))))
(DFunDef false "targetExamples" ((PVar "src")) (EApp (EVar "fst") (EApp (EVar "commentExamples") (EVar "src"))))
(DTypeSig true "targetNotRun" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NotRun"))))
(DFunDef false "targetNotRun" ((PVar "src")) (EApp (EVar "snd") (EApp (EVar "commentExamples") (EVar "src"))))
