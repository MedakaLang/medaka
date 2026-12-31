# META
source_lines=102
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_module.mdk — one module indexed, after the modules it imports.

import driver.load_records.{LoadedDecls}
import frontend.ast.{Decl}
import frontend.parser.{
  parseWithPositionsOpt, positionsDecls, DeclPos, Positions
}
import frontend.visibility.{useModuleIds, isSubjectIn}
import hash_map.{new as hmNew}
import support.util.{zipL}
import tools.refindex_context.{Ctx, hmSetC}
import tools.refindex_decl_walk.{walkDecls, walkSurface, walkExample}
import tools.refindex_defs.{collectDefs, collectPreludeValues}
import tools.refindex_exports.{addOwnToEnv, registerExports}
import tools.refindex_imports.{ImportScope(..), processImports}
import tools.refindex_order.{getSrc}
import tools.refindex_record.{Walk(..)}

indexModule : Ctx -> String -> String -> String -> Unit
indexModule ctx mid uri src = match parseWithPositionsOpt src
  None => ()
  Some (decls, positions) => indexParsed ctx mid uri decls positions

-- Index a parsed module of a project.
export
indexParsed : Ctx -> String -> String -> List Decl -> Positions -> Unit
indexParsed ctx mid uri decls positions =
  indexAs Whole ctx mid uri decls positions []

-- How much of a module is indexed: a project's own, uses included, or a library's,
-- which is its declarations and instances (`walkSurface`).
public export data Depth = Whole | Surface deriving (Eq)

-- [examples] are the file's doctests as declarations (`doctestDecls`), walked for the
-- names they use; they declare nothing.
export
indexAs : Depth ->
  Ctx ->
  String ->
  String ->
  List Decl ->
  Positions ->
  List (Decl, DeclPos) ->
  Unit
indexAs depth ctx mid uri decls positions examples =
  let paired = zipL decls (positionsDecls positions)
  let expSet = collectPreludeValues ctx mid decls
  let ownDefs = collectDefs ctx expSet mid uri paired
  let names = hmNew ()
  let aliases = hmNew ()
  let clashes = hmNew ()
  let sc = ImportScope {
    impCtx = ctx,
    impMe = mid,
    impEnv = names,
    impAlias = aliases,
    impClash = clashes,
    impTrack = isSubjectIn ctx.sibs mid,
  }
  processImports sc decls (map fst examples)
  addOwnToEnv ctx names clashes ownDefs
  registerExports ctx mid ownDefs decls
  hmSetC ctx ctx.modules mid (useModuleIds decls)
  let w = Walk {
    ctx = ctx,
    me = mid,
    uri = uri,
    names = names,
    aliases = aliases,
    clashes = clashes,
  }
  if depth == Surface then
    walkSurface w paired
  else
    walkDecls w paired
    each (walkExample w) examples

{- | The doctests [sources] of a file, which `doctestSources` gave, as declarations: each
   a function whose body is the example's expression at the place the file has it.  An
   example that does not parse as an expression is left out. -}
export
doctestDecls : List String -> List (Decl, DeclPos)
doctestDecls sources =
  flatMap
    (source => match parseWithPositionsOpt source
      Some (decls, positions) => zipL decls (positionsDecls positions)
      None => [])
    sources

export
processModules : Ctx ->
  (String -> Option String) ->
  List LoadedDecls ->
  <IO> Unit
processModules ctx read xs0 = go xs0
  where
    go [] = ()
    go (m :: rest) =
      match getSrc read m.path
        None => ()
        Some src => indexModule ctx m.modId m.path src
      go rest
# DESUGAR
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "positionsDecls" false) (mem "DeclPos" false) (mem "Positions" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false) (mem "isSubjectIn" false))))
(DUse false (UseGroup ("hash_map") ((mem "new" false "hmNew"))))
(DUse false (UseGroup ("support" "util") ((mem "zipL" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "hmSetC" false))))
(DUse false (UseGroup ("tools" "refindex_decl_walk") ((mem "walkDecls" false) (mem "walkSurface" false) (mem "walkExample" false))))
(DUse false (UseGroup ("tools" "refindex_defs") ((mem "collectDefs" false) (mem "collectPreludeValues" false))))
(DUse false (UseGroup ("tools" "refindex_exports") ((mem "addOwnToEnv" false) (mem "registerExports" false))))
(DUse false (UseGroup ("tools" "refindex_imports") ((mem "ImportScope" true) (mem "processImports" false))))
(DUse false (UseGroup ("tools" "refindex_order") ((mem "getSrc" false))))
(DUse false (UseGroup ("tools" "refindex_record") ((mem "Walk" true))))
(DTypeSig false "indexModule" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "indexModule" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "src")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EApp (EApp (EApp (EVar "indexParsed") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "decls")) (EVar "positions")))))
(DTypeSig true "indexParsed" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyCon "Unit")))))))
(DFunDef false "indexParsed" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "decls") (PVar "positions")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "indexAs") (EVar "Whole")) (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "decls")) (EVar "positions")) (EListLit)))
(DData Public "Depth" () ((variant "Whole" (ConPos)) (variant "Surface" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Depth")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Surface") (PCon "Surface")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "indexAs" (TyFun (TyCon "Depth") (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit")))))))))
(DFunDef false "indexAs" ((PVar "depth") (PVar "ctx") (PVar "mid") (PVar "uri") (PVar "decls") (PVar "positions") (PVar "examples")) (EBlock (DoLet false false (PVar "paired") (EApp (EApp (EVar "zipL") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions")))) (DoLet false false (PVar "expSet") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "ownDefs") (EApp (EApp (EApp (EApp (EApp (EVar "collectDefs") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "paired"))) (DoLet false false (PVar "names") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "aliases") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "clashes") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "sc") (ERecordCreate "ImportScope" ((fa "impCtx" (EVar "ctx")) (fa "impMe" (EVar "mid")) (fa "impEnv" (EVar "names")) (fa "impAlias" (EVar "aliases")) (fa "impClash" (EVar "clashes")) (fa "impTrack" (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EVar "ctx") "sibs")) (EVar "mid")))))) (DoExpr (EApp (EApp (EApp (EVar "processImports") (EVar "sc")) (EVar "decls")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "examples")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addOwnToEnv") (EVar "ctx")) (EVar "names")) (EVar "clashes")) (EVar "ownDefs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modules")) (EVar "mid")) (EApp (EVar "useModuleIds") (EVar "decls")))) (DoLet false false (PVar "w") (ERecordCreate "Walk" ((fa "ctx" (EVar "ctx")) (fa "me" (EVar "mid")) (fa "uri" (EVar "uri")) (fa "names" (EVar "names")) (fa "aliases" (EVar "aliases")) (fa "clashes" (EVar "clashes"))))) (DoExpr (EIf (EBinOp "==" (EVar "depth") (EVar "Surface")) (EApp (EApp (EVar "walkSurface") (EVar "w")) (EVar "paired")) (EBlock (DoExpr (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "paired"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkExample") (EVar "w"))) (EVar "examples"))))))))
(DTypeSig true "doctestDecls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos")))))
(DFunDef false "doctestDecls" ((PVar "sources")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "source")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "source")) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EVar "zipL") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions")))) (arm (PCon "None") () (EListLit))))) (EVar "sources")))
(DTypeSig true "processModules" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "processModules" ((PVar "ctx") (PVar "read") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "getSrc") (EVar "read")) (EFieldAccess (EVar "m") "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EApp (EVar "indexModule") (EVar "ctx")) (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "path")) (EVar "src"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
# MARK
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "positionsDecls" false) (mem "DeclPos" false) (mem "Positions" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false) (mem "isSubjectIn" false))))
(DUse false (UseGroup ("hash_map") ((mem "new" false "hmNew"))))
(DUse false (UseGroup ("support" "util") ((mem "zipL" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "hmSetC" false))))
(DUse false (UseGroup ("tools" "refindex_decl_walk") ((mem "walkDecls" false) (mem "walkSurface" false) (mem "walkExample" false))))
(DUse false (UseGroup ("tools" "refindex_defs") ((mem "collectDefs" false) (mem "collectPreludeValues" false))))
(DUse false (UseGroup ("tools" "refindex_exports") ((mem "addOwnToEnv" false) (mem "registerExports" false))))
(DUse false (UseGroup ("tools" "refindex_imports") ((mem "ImportScope" true) (mem "processImports" false))))
(DUse false (UseGroup ("tools" "refindex_order") ((mem "getSrc" false))))
(DUse false (UseGroup ("tools" "refindex_record") ((mem "Walk" true))))
(DTypeSig false "indexModule" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "indexModule" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "src")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EApp (EApp (EApp (EVar "indexParsed") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "decls")) (EVar "positions")))))
(DTypeSig true "indexParsed" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyCon "Unit")))))))
(DFunDef false "indexParsed" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "decls") (PVar "positions")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "indexAs") (EVar "Whole")) (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "decls")) (EVar "positions")) (EListLit)))
(DData Public "Depth" () ((variant "Whole" (ConPos)) (variant "Surface" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Depth")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Surface") (PCon "Surface")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "indexAs" (TyFun (TyCon "Depth") (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyCon "Unit")))))))))
(DFunDef false "indexAs" ((PVar "depth") (PVar "ctx") (PVar "mid") (PVar "uri") (PVar "decls") (PVar "positions") (PVar "examples")) (EBlock (DoLet false false (PVar "paired") (EApp (EApp (EVar "zipL") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions")))) (DoLet false false (PVar "expSet") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "ownDefs") (EApp (EApp (EApp (EApp (EApp (EVar "collectDefs") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "paired"))) (DoLet false false (PVar "names") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "aliases") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "clashes") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "sc") (ERecordCreate "ImportScope" ((fa "impCtx" (EVar "ctx")) (fa "impMe" (EVar "mid")) (fa "impEnv" (EVar "names")) (fa "impAlias" (EVar "aliases")) (fa "impClash" (EVar "clashes")) (fa "impTrack" (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EVar "ctx") "sibs")) (EVar "mid")))))) (DoExpr (EApp (EApp (EApp (EVar "processImports") (EVar "sc")) (EVar "decls")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "examples")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addOwnToEnv") (EVar "ctx")) (EVar "names")) (EVar "clashes")) (EVar "ownDefs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modules")) (EVar "mid")) (EApp (EVar "useModuleIds") (EVar "decls")))) (DoLet false false (PVar "w") (ERecordCreate "Walk" ((fa "ctx" (EVar "ctx")) (fa "me" (EVar "mid")) (fa "uri" (EVar "uri")) (fa "names" (EVar "names")) (fa "aliases" (EVar "aliases")) (fa "clashes" (EVar "clashes"))))) (DoExpr (EIf (EBinOp "==" (EVar "depth") (EVar "Surface")) (EApp (EApp (EVar "walkSurface") (EVar "w")) (EVar "paired")) (EBlock (DoExpr (EApp (EApp (EVar "walkDecls") (EVar "w")) (EVar "paired"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkExample") (EVar "w"))) (EVar "examples"))))))))
(DTypeSig true "doctestDecls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos")))))
(DFunDef false "doctestDecls" ((PVar "sources")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "source")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "source")) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EApp (EApp (EVar "zipL") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions")))) (arm (PCon "None") () (EListLit))))) (EVar "sources")))
(DTypeSig true "processModules" (TyFun (TyCon "Ctx") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "processModules" ((PVar "ctx") (PVar "read") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "getSrc") (EVar "read")) (EFieldAccess (EVar "m") "path")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EApp (EVar "indexModule") (EVar "ctx")) (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "path")) (EVar "src"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
