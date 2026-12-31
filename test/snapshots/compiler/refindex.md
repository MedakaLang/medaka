# META
source_lines=126
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex.mdk — where each name of a project is declared and
-- used, for the language server and `tools/agent_symbols.mdk`: the builds of an index
-- (`RefIndex`, `tools/refindex_data.mdk`) from a loaded program or from a project's files.
--
-- One walk over the loader's `(modId, path, decls)` list in dependency order fills
-- hash maps by a name's key (`tools/refindex_keys.mdk`).
--
-- The build is linear in the project's size: every lookup is a hash probe and
-- every append a push.  The one scan is of the scopes a local name is in
-- (`lookupScope`), which is bounded by how deeply the source nests and is counted
-- by `bump`.  test/diff_compiler_references_scaling.sh grades `riOps` at N and 2N.

import driver.test_siblings.{siblingPairsAmong, siblingPairsOf}
import driver.loader.{loadProgramFilesLocatedCachedE}
import frontend.ast.{Decl}
import frontend.parser.{parseWithPositionsOpt, Positions}
import hash_map.{new as hmNew, get as hmGet, insertInPlace as hmSet}
import support.ordmap.{omEmpty}
import tools.refindex_context.{newCtx, indexOf}
import tools.refindex_data.{RefIndex}
import tools.refindex_module.{indexParsed, processModules}
import tools.refindex_order.{getSrc, noOverride, midPathsOf, topoOrderModules}
import tools.refindex_prelude.{seedPrelude}

emptyIndex : Unit -> RefIndex
emptyIndex _ = indexOf (newCtx [])

-- The index of what [entry] imports, itself included; empty when that does not load.
-- [read] answers the text of a file open in an editor, `None` for the one on disk.
buildRefIndex : (String -> Option String) ->
  String ->
  List String ->
  String ->
  String ->
  <IO> RefIndex
buildRefIndex read entry roots runtimeSrc coreSrc =
  let parseCache = Ref omEmpty
  match loadProgramFilesLocatedCachedE parseCache read entry roots
    Err _ => emptyIndex ()
    Ok mods =>
      let ctx = newCtx (siblingPairsOf roots mods)
      seedPrelude ctx "runtime" runtimeSrc
      seedPrelude ctx "core" coreSrc
      -- `riOps` counts the work on the project alone: the constant cost of the prelude
      -- would hide its growth.
      ctx.opCnt := 0
      processModules ctx read mods
      indexOf ctx

-- `buildRefIndex` of the files on disk.
export
buildRefIndexDisk : String -> List String -> String -> String -> <IO> RefIndex
buildRefIndexDisk entry roots runtimeSrc coreSrc =
  buildRefIndex noOverride entry roots runtimeSrc coreSrc

-- The index of every `.mdk` file under [projectRoot], so that a use in a file nothing the
-- caller has open imports is found too.  A file that cannot be read or does not parse is
-- left out.  [read] is as for `buildRefIndex`.
buildRefIndexProject : (String -> Option String) ->
  String ->
  String ->
  String ->
  <IO> RefIndex
buildRefIndexProject read projectRoot runtimeSrc coreSrc =
  buildRefIndexOver
    (_path src => parseWithPositionsOpt src)
    projectRoot
    (projectSources read projectRoot)
    runtimeSrc
    coreSrc

-- One file of a project: the module id and path it is indexed under, and its text, or
-- `None` when it cannot be read.
export data ProjectSource = ProjectSource {
  psModule : String,
  psPath : String,
  psText : Option String,
} deriving (Eq)

{- | Every `.mdk` file under [projectRoot] with the text [read] or the disk has for it, in
   path order: all that `buildRefIndexOver` reads of the project. -}
projectSources : (String -> <FileRead> Option String) ->
  String ->
  <IO> List ProjectSource
projectSources read projectRoot =
  map
    ((mid, path) => ProjectSource {
      psModule = mid,
      psPath = path,
      psText = getSrc read path,
    })
    (midPathsOf projectRoot)

{- | The index of the project at [projectRoot] whose files are [sources].  [parse] answers
   the parse of a file's text. -}
buildRefIndexOver : (String -> String -> <FileRead> Option (List Decl, Positions)) ->
  String ->
  List ProjectSource ->
  String ->
  String ->
  <IO> RefIndex
buildRefIndexOver parse projectRoot sources runtimeSrc coreSrc =
  let midPaths = map (s => (s.psModule, s.psPath)) sources
  let texts = hmNew ()
  each
    (source => match source.psText
      Some text => hmSet source.psPath text texts
      None => ())
    sources
  let read path = hmGet path texts
  let ctx = newCtx (siblingPairsAmong [projectRoot] midPaths)
  seedPrelude ctx "runtime" runtimeSrc
  seedPrelude ctx "core" coreSrc
  -- as in `buildRefIndex`, the prelude is not counted
  ctx.opCnt := 0
  let mods = topoOrderModules ctx read parse [] midPaths
  each
    ((mid, path, decls, positions) => indexParsed ctx mid path decls positions)
    mods
  indexOf ctx

-- `buildRefIndexProject` of the files on disk.
export
buildRefIndexProjectDisk : String -> String -> String -> <IO> RefIndex
buildRefIndexProjectDisk projectRoot runtimeSrc coreSrc =
  buildRefIndexProject noOverride projectRoot runtimeSrc coreSrc
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "test_siblings") ((mem "siblingPairsAmong" false) (mem "siblingPairsOf" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedCachedE" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "Positions" false))))
(DUse false (UseGroup ("hash_map") ((mem "new" false "hmNew") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet"))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "newCtx" false) (mem "indexOf" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "RefIndex" false))))
(DUse false (UseGroup ("tools" "refindex_module") ((mem "indexParsed" false) (mem "processModules" false))))
(DUse false (UseGroup ("tools" "refindex_order") ((mem "getSrc" false) (mem "noOverride" false) (mem "midPathsOf" false) (mem "topoOrderModules" false))))
(DUse false (UseGroup ("tools" "refindex_prelude") ((mem "seedPrelude" false))))
(DTypeSig false "emptyIndex" (TyFun (TyCon "Unit") (TyCon "RefIndex")))
(DFunDef false "emptyIndex" (PWild) (EApp (EVar "indexOf") (EApp (EVar "newCtx") (EListLit))))
(DTypeSig false "buildRefIndex" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))))
(DFunDef false "buildRefIndex" ((PVar "read") (PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "parseCache") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedE") (EVar "parseCache")) (EVar "read")) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EApp (EVar "emptyIndex") (ELit LUnit))) (arm (PCon "Ok" (PVar "mods")) () (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods")))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "runtime"))) (EVar "runtimeSrc"))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "core"))) (EVar "coreSrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "processModules") (EVar "ctx")) (EVar "read")) (EVar "mods"))) (DoExpr (EApp (EVar "indexOf") (EVar "ctx")))))))))
(DTypeSig true "buildRefIndexDisk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex")))))))
(DFunDef false "buildRefIndexDisk" ((PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndex") (EVar "noOverride")) (EVar "entry")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DTypeSig false "buildRefIndexProject" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex")))))))
(DFunDef false "buildRefIndexProject" ((PVar "read") (PVar "projectRoot") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndexOver") (ELam ((PVar "_path") (PVar "src")) (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (EVar "projectRoot")) (EApp (EApp (EVar "projectSources") (EVar "read")) (EVar "projectRoot"))) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DData Abstract "ProjectSource" () ((variant "ProjectSource" (ConNamed (field "psModule" (TyCon "String")) (field "psPath" (TyCon "String")) (field "psText" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ProjectSource")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ProjectSource" ((rf "psModule" (PVar "$der$a0")) (rf "psPath" (PVar "$der$a1")) (rf "psText" (PVar "$der$a2"))) false) (PRec "ProjectSource" ((rf "psModule" (PVar "$der$b0")) (rf "psPath" (PVar "$der$b1")) (rf "psText" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DTypeSig false "projectSources" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ProjectSource"))))))
(DFunDef false "projectSources" ((PVar "read") (PVar "projectRoot")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ERecordCreate "ProjectSource" ((fa "psModule" (EVar "mid")) (fa "psPath" (EVar "path")) (fa "psText" (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path"))))))) (EApp (EVar "midPathsOf") (EVar "projectRoot"))))
(DTypeSig false "buildRefIndexOver" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ProjectSource")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))))
(DFunDef false "buildRefIndexOver" ((PVar "parse") (PVar "projectRoot") (PVar "sources") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "midPaths") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "psModule") (EFieldAccess (EVar "s") "psPath")))) (EVar "sources"))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "source")) (EMatch (EFieldAccess (EVar "source") "psText") (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "source") "psPath")) (EVar "text")) (EVar "texts"))) (arm (PCon "None") () (ELit LUnit))))) (EVar "sources"))) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")))) (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsAmong") (EListLit (EVar "projectRoot"))) (EVar "midPaths")))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "runtime"))) (EVar "runtimeSrc"))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "core"))) (EVar "coreSrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 0)))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EApp (EVar "topoOrderModules") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EListLit)) (EVar "midPaths"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "mid") (PVar "path") (PVar "decls") (PVar "positions"))) (EApp (EApp (EApp (EApp (EApp (EVar "indexParsed") (EVar "ctx")) (EVar "mid")) (EVar "path")) (EVar "decls")) (EVar "positions")))) (EVar "mods"))) (DoExpr (EApp (EVar "indexOf") (EVar "ctx")))))
(DTypeSig true "buildRefIndexProjectDisk" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))
(DFunDef false "buildRefIndexProjectDisk" ((PVar "projectRoot") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EVar "buildRefIndexProject") (EVar "noOverride")) (EVar "projectRoot")) (EVar "runtimeSrc")) (EVar "coreSrc")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "test_siblings") ((mem "siblingPairsAmong" false) (mem "siblingPairsOf" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedCachedE" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "Positions" false))))
(DUse false (UseGroup ("hash_map") ((mem "new" false "hmNew") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet"))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "newCtx" false) (mem "indexOf" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "RefIndex" false))))
(DUse false (UseGroup ("tools" "refindex_module") ((mem "indexParsed" false) (mem "processModules" false))))
(DUse false (UseGroup ("tools" "refindex_order") ((mem "getSrc" false) (mem "noOverride" false) (mem "midPathsOf" false) (mem "topoOrderModules" false))))
(DUse false (UseGroup ("tools" "refindex_prelude") ((mem "seedPrelude" false))))
(DTypeSig false "emptyIndex" (TyFun (TyCon "Unit") (TyCon "RefIndex")))
(DFunDef false "emptyIndex" (PWild) (EApp (EVar "indexOf") (EApp (EVar "newCtx") (EListLit))))
(DTypeSig false "buildRefIndex" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))))
(DFunDef false "buildRefIndex" ((PVar "read") (PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "parseCache") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedE") (EVar "parseCache")) (EVar "read")) (EVar "entry")) (EVar "roots")) (arm (PCon "Err" PWild) () (EApp (EVar "emptyIndex") (ELit LUnit))) (arm (PCon "Ok" (PVar "mods")) () (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "mods")))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "runtime"))) (EVar "runtimeSrc"))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "core"))) (EVar "coreSrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "processModules") (EVar "ctx")) (EVar "read")) (EVar "mods"))) (DoExpr (EApp (EVar "indexOf") (EVar "ctx")))))))))
(DTypeSig true "buildRefIndexDisk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex")))))))
(DFunDef false "buildRefIndexDisk" ((PVar "entry") (PVar "roots") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndex") (EVar "noOverride")) (EVar "entry")) (EVar "roots")) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DTypeSig false "buildRefIndexProject" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex")))))))
(DFunDef false "buildRefIndexProject" ((PVar "read") (PVar "projectRoot") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EApp (EVar "buildRefIndexOver") (ELam ((PVar "_path") (PVar "src")) (EApp (EVar "parseWithPositionsOpt") (EVar "src")))) (EVar "projectRoot")) (EApp (EApp (EVar "projectSources") (EVar "read")) (EVar "projectRoot"))) (EVar "runtimeSrc")) (EVar "coreSrc")))
(DData Abstract "ProjectSource" () ((variant "ProjectSource" (ConNamed (field "psModule" (TyCon "String")) (field "psPath" (TyCon "String")) (field "psText" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "ProjectSource")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ProjectSource" ((rf "psModule" (PVar "$der$a0")) (rf "psPath" (PVar "$der$a1")) (rf "psText" (PVar "$der$a2"))) false) (PRec "ProjectSource" ((rf "psModule" (PVar "$der$b0")) (rf "psPath" (PVar "$der$b1")) (rf "psText" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DTypeSig false "projectSources" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ProjectSource"))))))
(DFunDef false "projectSources" ((PVar "read") (PVar "projectRoot")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ERecordCreate "ProjectSource" ((fa "psModule" (EVar "mid")) (fa "psPath" (EVar "path")) (fa "psText" (EApp (EApp (EVar "getSrc") (EVar "read")) (EVar "path"))))))) (EApp (EVar "midPathsOf") (EVar "projectRoot"))))
(DTypeSig false "buildRefIndexOver" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ProjectSource")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))))
(DFunDef false "buildRefIndexOver" ((PVar "parse") (PVar "projectRoot") (PVar "sources") (PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PVar "midPaths") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "psModule") (EFieldAccess (EVar "s") "psPath")))) (EVar "sources"))) (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "source")) (EMatch (EFieldAccess (EVar "source") "psText") (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "source") "psPath")) (EVar "text")) (EVar "texts"))) (arm (PCon "None") () (ELit LUnit))))) (EVar "sources"))) (DoLet false true (PVar "read") (ELam ((PVar "path")) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")))) (DoLet false false (PVar "ctx") (EApp (EVar "newCtx") (EApp (EApp (EVar "siblingPairsAmong") (EListLit (EVar "projectRoot"))) (EVar "midPaths")))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "runtime"))) (EVar "runtimeSrc"))) (DoExpr (EApp (EApp (EApp (EVar "seedPrelude") (EVar "ctx")) (ELit (LString "core"))) (EVar "coreSrc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "opCnt")) (ELit (LInt 0)))) (DoLet false false (PVar "mods") (EApp (EApp (EApp (EApp (EApp (EVar "topoOrderModules") (EVar "ctx")) (EVar "read")) (EVar "parse")) (EListLit)) (EVar "midPaths"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "mid") (PVar "path") (PVar "decls") (PVar "positions"))) (EApp (EApp (EApp (EApp (EApp (EVar "indexParsed") (EVar "ctx")) (EVar "mid")) (EVar "path")) (EVar "decls")) (EVar "positions")))) (EVar "mods"))) (DoExpr (EApp (EVar "indexOf") (EVar "ctx")))))
(DTypeSig true "buildRefIndexProjectDisk" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "RefIndex"))))))
(DFunDef false "buildRefIndexProjectDisk" ((PVar "projectRoot") (PVar "runtimeSrc") (PVar "coreSrc")) (EApp (EApp (EApp (EApp (EVar "buildRefIndexProject") (EVar "noOverride")) (EVar "projectRoot")) (EVar "runtimeSrc")) (EVar "coreSrc")))
