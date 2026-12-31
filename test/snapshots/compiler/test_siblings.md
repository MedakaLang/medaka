# META
source_lines=93
stages=DESUGAR,MARK
# SOURCE
-- The test-sibling relation: which module a `*_test.mdk` file tests, and the pairs of
-- a loaded graph.

import support.path.{dirOf, canonicalOrSelf}
import frontend.ast.{SiblingPair(..)}
import driver.package_graph.{entryDirOfRoots}
import string as Str
import support.util.{
  anyList,
  endsWith,
  testFileSuffix,
}

import driver.load_records.{LoadedDecls(..), idAndPath}
import driver.module_mint.{canonicalPathId}
import driver.project_manifest.{readDeps}
import driver.search_roots.{findProjectRootOrSelf}

-- The test-sibling relation: `path` is the sibling of the file `<dir>/<m>.mdk` exactly
-- when it is `<dir>/<m>_test.mdk`, `m` does not itself end in `_test` (one level only),
-- the subject exists, and both lie in one directory after `canonicalizePath` (so in
-- one project).  Answers the subject's key (`canonicalPathId`).  The relation is
-- physical, never a module-id comparison: stdlib ids are bare names, so a user root's
-- `net_test.mdk` is not the sibling of stdlib `net`.
siblingSubjectId : List (String, String) ->
  List String ->
  String ->
  <IO> Option String
siblingSubjectId deps roots path =
  let cPath = canonicalOrSelf path
  let cDir = dirOf cPath
  flatMap
    (subject =>
      let subjectPath = stringConcat [cDir, "/", subject]
      if not (fileExists subjectPath) then
        None
      else
        let cSubject = canonicalOrSelf subjectPath
        if dirOf cSubject == cDir then
          Some (canonicalPathId deps roots cSubject)
        else
          None)
    (siblingSubjectName (Str.drop (stringLength cDir + 1) cPath))

-- The graph's test sibling pairs: every module, wherever it
-- sits in the graph, whose file is the test sibling of a module the graph loaded
-- (`siblingSubjectId`, with the dependency roots the loader read for it).  They are
-- read here, apart from the drivers that check a graph, so that a tool which only
-- reads a graph's names (`tools/refindex.mdk`) imports no checker.
export
siblingPairsOf : List String -> List LoadedDecls -> <IO> List SiblingPair
siblingPairsOf roots mods = siblingPairsAmong roots (map idAndPath mods)

-- `siblingPairsOf` for the modules [files] names, each with its path.
export
siblingPairsAmong : List String ->
  List (String, String) ->
  <IO> List SiblingPair
siblingPairsAmong roots files =
  flatMap ((mid, path) => siblingPairFor roots files mid path) files

-- Module [mid]'s pair when the file at [path] is a test sibling whose subject is
-- among [files].  Only a `_test.mdk` file reads its project's dependency roots.
export
siblingPairFor : List String ->
  List (String, String) ->
  String ->
  String ->
  <IO> List SiblingPair
siblingPairFor roots files mid path =
  if endsWith "_test.mdk" (canonicalOrSelf path) then
    let home = entryDirOfRoots roots path
    let deps = readDeps (findProjectRootOrSelf home)
    match siblingSubjectId deps roots path
      Some subject =>
        if anyList ((other, _) => other == subject) files then
          [SiblingPair { spSibling = mid, spSubject = subject }]
        else
          []
      None => []
  else
    []

-- `foo_test.mdk` → `foo.mdk`; a name without the `_test.mdk` suffix, or whose
-- subject would itself be a test file, has no subject.
siblingSubjectName : String -> Option String
siblingSubjectName file =
  Str.stripSuffix testFileSuffix file
    |> flatMap (stem =>
      if endsWith "_test" stem || stringLength stem == 0 then
        None
      else
        Some "\{stem}.mdk")
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" true))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "endsWith" false) (mem "testFileSuffix" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRootOrSelf" false))))
(DTypeSig false "siblingSubjectId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "siblingSubjectId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "cDir") (EApp (EVar "dirOf") (EVar "cPath"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "subject")) (EBlock (DoLet false false (PVar "subjectPath") (EApp (EVar "stringConcat") (EListLit (EVar "cDir") (ELit (LString "/")) (EVar "subject")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "subjectPath"))) (EVar "None") (EBlock (DoLet false false (PVar "cSubject") (EApp (EVar "canonicalOrSelf") (EVar "subjectPath"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "dirOf") (EVar "cSubject")) (EVar "cDir")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "cSubject"))) (EVar "None"))))))))) (EApp (EVar "siblingSubjectName") (EApp (EApp (EVar "Str.drop") (EBinOp "+" (EApp (EVar "stringLength") (EVar "cDir")) (ELit (LInt 1)))) (EVar "cPath")))))))
(DTypeSig true "siblingPairsOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))
(DFunDef false "siblingPairsOf" ((PVar "roots") (PVar "mods")) (EApp (EApp (EVar "siblingPairsAmong") (EVar "roots")) (EApp (EApp (EVar "map") (EVar "idAndPath")) (EVar "mods"))))
(DTypeSig true "siblingPairsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))
(DFunDef false "siblingPairsAmong" ((PVar "roots") (PVar "files")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "path"))) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "files")) (EVar "mid")) (EVar "path")))) (EVar "files")))
(DTypeSig true "siblingPairFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))))
(DFunDef false "siblingPairFor" ((PVar "roots") (PVar "files") (PVar "mid") (PVar "path")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EApp (EVar "canonicalOrSelf") (EVar "path"))) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "path"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "siblingSubjectId") (EVar "deps")) (EVar "roots")) (EVar "path")) (arm (PCon "Some" (PVar "subject")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "==" (EVar "other") (EVar "subject")))) (EVar "files")) (EListLit (ERecordCreate "SiblingPair" ((fa "spSibling" (EVar "mid")) (fa "spSubject" (EVar "subject"))))) (EListLit))) (arm (PCon "None") () (EListLit))))) (EListLit)))
(DTypeSig false "siblingSubjectName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "siblingSubjectName" ((PVar "file")) (EBinOp "|>" (EApp (EApp (EVar "Str.stripSuffix") (EVar "testFileSuffix")) (EVar "file")) (EApp (EVar "flatMap") (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "stem")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mdk")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" true))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "endsWith" false) (mem "testFileSuffix" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRootOrSelf" false))))
(DTypeSig false "siblingSubjectId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "siblingSubjectId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "cDir") (EApp (EVar "dirOf") (EVar "cPath"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "subject")) (EBlock (DoLet false false (PVar "subjectPath") (EApp (EVar "stringConcat") (EListLit (EVar "cDir") (ELit (LString "/")) (EVar "subject")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "subjectPath"))) (EVar "None") (EBlock (DoLet false false (PVar "cSubject") (EApp (EVar "canonicalOrSelf") (EVar "subjectPath"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "dirOf") (EVar "cSubject")) (EVar "cDir")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "cSubject"))) (EVar "None"))))))))) (EApp (EVar "siblingSubjectName") (EApp (EApp (EVar "Str.drop") (EBinOp "+" (EApp (EVar "stringLength") (EVar "cDir")) (ELit (LInt 1)))) (EVar "cPath")))))))
(DTypeSig true "siblingPairsOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))
(DFunDef false "siblingPairsOf" ((PVar "roots") (PVar "mods")) (EApp (EApp (EVar "siblingPairsAmong") (EVar "roots")) (EApp (EApp (EMethodRef "map") (EVar "idAndPath")) (EVar "mods"))))
(DTypeSig true "siblingPairsAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))
(DFunDef false "siblingPairsAmong" ((PVar "roots") (PVar "files")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "path"))) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "files")) (EVar "mid")) (EVar "path")))) (EVar "files")))
(DTypeSig true "siblingPairFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))))
(DFunDef false "siblingPairFor" ((PVar "roots") (PVar "files") (PVar "mid") (PVar "path")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EApp (EVar "canonicalOrSelf") (EVar "path"))) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "path"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "siblingSubjectId") (EVar "deps")) (EVar "roots")) (EVar "path")) (arm (PCon "Some" (PVar "subject")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "==" (EVar "other") (EVar "subject")))) (EVar "files")) (EListLit (ERecordCreate "SiblingPair" ((fa "spSibling" (EVar "mid")) (fa "spSubject" (EVar "subject"))))) (EListLit))) (arm (PCon "None") () (EListLit))))) (EListLit)))
(DTypeSig false "siblingSubjectName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "siblingSubjectName" ((PVar "file")) (EBinOp "|>" (EApp (EApp (EVar "Str.stripSuffix") (EVar "testFileSuffix")) (EVar "file")) (EApp (EDictApp "flatMap") (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "stem")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mdk")))))))))
