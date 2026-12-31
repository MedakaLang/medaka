# META
source_lines=116
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_prelude.mdk — the names of `core` and `runtime` every module has in
-- scope.

import frontend.ast.{IfaceMethod, Variant(..), Decl(..), ExternDecl(..)}
import frontend.parser.{parseWithPositionsOpt, Positions}
import hash_map.{HashMap, get as hmGet}
import tools.refindex_context.{Ctx, NameRow(..), hmGetC, hmSetC, importRowKey}
import tools.refindex_defs.{collectPreludeValues, dataIsPub}
import tools.refindex_exports.{addExports}
import tools.refindex_keys.{
  nsVal, nsTy, nsCtor, nsMethod, nsIface, nsEffect, mkKey
}
import tools.refindex_sites.{ifName}

-- The last parse of each prelude module, by its source text, so an edited one is parsed
-- again.
preludeParseRuntime : Ref (Option (String, Option (List Decl, Positions)))
preludeParseRuntime = Ref None

preludeParseCore : Ref (Option (String, Option (List Decl, Positions)))
preludeParseCore = Ref None

preludeParseMemo : String -> String -> Option (List Decl, Positions)
preludeParseMemo mid src =
  let slot = if mid == "runtime" then preludeParseRuntime else preludeParseCore
  match !slot
    Some (k, r) if k == src => r
    _ =>
      let r = parseWithPositionsOpt src
      slot := Some (src, r)
      r

-- Enter what the prelude module [mid] exports, so that the uses of a prelude name have one
-- key.  Its declarations are no definition sites and its bodies are not walked: the index
-- is of the project, whose own `impl` of a prelude interface joins the method's key.
export
seedPrelude : Ctx -> String -> String -> Unit
seedPrelude ctx mid src = match preludeParseMemo mid src
  None => ()
  Some (decls, _) =>
    let expSet = collectPreludeValues ctx mid decls
    addExports ctx mid (preludeDefEntries expSet mid decls)
    fillPrelude ctx

-- The names a prelude module exports, [expSet] being its exported values.
export
preludeDefEntries : HashMap String Unit -> String -> List Decl -> List NameRow
preludeDefEntries expSet mid xs0 = go xs0
  where
    go [] = []
    go (d :: rest) = preludeDefsOfDecl expSet mid d ++ go rest

preludeDefsOfDecl : HashMap String Unit -> String -> Decl -> List NameRow
preludeDefsOfDecl expSet mid x0 = go x0
  where
    go (DFunDef pub n _ _ _ _) = valEntry expSet mid pub n
    go (DExtern (ExternDecl { edPub = pub, edName = n, ... })) =
      valEntry expSet mid pub n
    go (DData { dataVis = vis, dataName = n, dataCtors = variants }) =
      consIf
        (dataIsPub vis)
        (ownRow mid nsTy n)
        (flatMap (preludeVariant mid) variants)
    go (DNewtype { newtypePub = True, newtypeName = n, newtypeCtor = con }) =
      [ownRow mid nsTy n, ownRow mid nsCtor con]
    go (DTypeAlias { tyAliasPub = True, tyAliasName = n }) = [ownRow mid nsTy n]
    go (DEffect pub n _ _ _ _) = if pub then [ownRow mid nsEffect n] else []
    -- a project's `impl Eq T` finds the origin of `Eq` in `nsIface`
    go (DInterface { pub, name, methods, ... }) =
      consIf
        pub
        (ownRow mid nsTy name)
        (consIf pub (ownRow mid nsIface name) (map (preludeMethod mid) methods))
    go (DAttrib _ inner) = go inner
    go _ = []

valEntry : HashMap String Unit -> String -> Bool -> String -> List NameRow
valEntry expSet mid pub n =
  if pub || memberOfRaw expSet n then [ownRow mid nsVal n] else []

memberOfRaw : HashMap String Unit -> String -> Bool
memberOfRaw s k = isSome (hmGet k s)

preludeVariant : String -> Variant -> List NameRow
preludeVariant mid (Variant cn _) = [ownRow mid nsCtor cn]

preludeMethod : String -> IfaceMethod -> NameRow
preludeMethod mid m = ownRow mid nsMethod (ifName m)

-- [name] as module [mid] declares it.
ownRow : String -> String -> String -> NameRow
ownRow mid ns name = NameRow ns name (mkKey mid ns name)

consIf : Bool -> a -> List a -> List a
consIf False _ xs = xs
consIf True x xs = x :: xs

-- The scope every module starts from: `core`'s exports, then `runtime`'s.  Each
-- module reads it behind its own scope, so a file costs its own names only.
export
fillPrelude : Ctx -> Unit
fillPrelude ctx = each (bindPrelude ctx) preludeModules

bindPrelude : Ctx -> String -> Unit
bindPrelude ctx mid = match hmGetC ctx ctx.modExp mid
  None => ()
  Some rows => bindRows ctx rows

export
bindRows : Ctx -> List NameRow -> Unit
bindRows ctx rows =
  each (row => hmSetC ctx ctx.prelude (importRowKey row) row.key) rows

export
preludeModules : List String
preludeModules = ["core", "runtime"]
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "IfaceMethod" false) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "Positions" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet"))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "NameRow" true) (mem "hmGetC" false) (mem "hmSetC" false) (mem "importRowKey" false))))
(DUse false (UseGroup ("tools" "refindex_defs") ((mem "collectPreludeValues" false) (mem "dataIsPub" false))))
(DUse false (UseGroup ("tools" "refindex_exports") ((mem "addExports" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsMethod" false) (mem "nsIface" false) (mem "nsEffect" false) (mem "mkKey" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "ifName" false))))
(DTypeSig false "preludeParseRuntime" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "preludeParseRuntime" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeParseCore" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "preludeParseCore" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeParseMemo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))
(DFunDef false "preludeParseMemo" ((PVar "mid") (PVar "src")) (EBlock (DoLet false false (PVar "slot") (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EVar "preludeParseRuntime") (EVar "preludeParseCore"))) (DoExpr (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "r"))) ((GBool (EBinOp "==" (EVar "k") (EVar "src")))) (EVar "r")) (arm PWild () (EBlock (DoLet false false (PVar "r") (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "r"))))) (DoExpr (EVar "r"))))))))
(DTypeSig true "seedPrelude" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "seedPrelude" ((PVar "ctx") (PVar "mid") (PVar "src")) (EMatch (EApp (EApp (EVar "preludeParseMemo") (EVar "mid")) (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "expSet") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "mid")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "addExports") (EVar "ctx")) (EVar "mid")) (EApp (EApp (EApp (EVar "preludeDefEntries") (EVar "expSet")) (EVar "mid")) (EVar "decls")))) (DoExpr (EApp (EVar "fillPrelude") (EVar "ctx")))))))
(DTypeSig true "preludeDefEntries" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "preludeDefEntries" ((PVar "expSet") (PVar "mid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "d") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "preludeDefsOfDecl") (EVar "expSet")) (EVar "mid")) (EVar "d")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "preludeDefsOfDecl" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "preludeDefsOfDecl" ((PVar "expSet") (PVar "mid") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EApp (EApp (EApp (EApp (EVar "valEntry") (EVar "expSet")) (EVar "mid")) (EVar "pub")) (EVar "n"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n"))) true))) (EApp (EApp (EApp (EApp (EVar "valEntry") (EVar "expSet")) (EVar "mid")) (EVar "pub")) (EVar "n"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EApp (EVar "consIf") (EApp (EVar "dataIsPub") (EVar "vis"))) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "preludeVariant") (EVar "mid"))) (EVar "variants")))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false)) (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsCtor")) (EVar "con")))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PCon "True")) (rf "tyAliasName" (PVar "n"))) false)) (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsTy")) (EVar "n")))) (clause ((PCon "DEffect" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EIf (EVar "pub") (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsEffect")) (EVar "n"))) (EListLit))) (clause ((PRec "DInterface" ((rf "pub" None) (rf "name" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EVar "consIf") (EVar "pub")) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (EApp (EApp (EApp (EVar "consIf") (EVar "pub")) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EApp (EApp (EVar "map") (EApp (EVar "preludeMethod") (EVar "mid"))) (EVar "methods"))))) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "valEntry" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "valEntry" ((PVar "expSet") (PVar "mid") (PVar "pub") (PVar "n")) (EIf (EBinOp "||" (EVar "pub") (EApp (EApp (EVar "memberOfRaw") (EVar "expSet")) (EVar "n"))) (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EListLit)))
(DTypeSig false "memberOfRaw" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "memberOfRaw" ((PVar "s") (PVar "k")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "k")) (EVar "s"))))
(DTypeSig false "preludeVariant" (TyFun (TyCon "String") (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "preludeVariant" ((PVar "mid") (PCon "Variant" (PVar "cn") PWild)) (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))
(DTypeSig false "preludeMethod" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyCon "NameRow"))))
(DFunDef false "preludeMethod" ((PVar "mid") (PVar "m")) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))))
(DTypeSig false "ownRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "NameRow")))))
(DFunDef false "ownRow" ((PVar "mid") (PVar "ns") (PVar "name")) (EApp (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))))
(DTypeSig false "consIf" (TyFun (TyCon "Bool") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "consIf" ((PCon "False") PWild (PVar "xs")) (EVar "xs"))
(DFunDef false "consIf" ((PCon "True") (PVar "x") (PVar "xs")) (EBinOp "::" (EVar "x") (EVar "xs")))
(DTypeSig true "fillPrelude" (TyFun (TyCon "Ctx") (TyCon "Unit")))
(DFunDef false "fillPrelude" ((PVar "ctx")) (EApp (EApp (EVar "each") (EApp (EVar "bindPrelude") (EVar "ctx"))) (EVar "preludeModules")))
(DTypeSig false "bindPrelude" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "bindPrelude" ((PVar "ctx") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modExp")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "bindRows") (EVar "ctx")) (EVar "rows")))))
(DTypeSig true "bindRows" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyCon "Unit"))))
(DFunDef false "bindRows" ((PVar "ctx") (PVar "rows")) (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "prelude")) (EApp (EVar "importRowKey") (EVar "row"))) (EFieldAccess (EVar "row") "key")))) (EVar "rows")))
(DTypeSig true "preludeModules" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "preludeModules" () (EListLit (ELit (LString "core")) (ELit (LString "runtime"))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "IfaceMethod" false) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "Positions" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet"))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "NameRow" true) (mem "hmGetC" false) (mem "hmSetC" false) (mem "importRowKey" false))))
(DUse false (UseGroup ("tools" "refindex_defs") ((mem "collectPreludeValues" false) (mem "dataIsPub" false))))
(DUse false (UseGroup ("tools" "refindex_exports") ((mem "addExports" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsMethod" false) (mem "nsIface" false) (mem "nsEffect" false) (mem "mkKey" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "ifName" false))))
(DTypeSig false "preludeParseRuntime" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "preludeParseRuntime" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeParseCore" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions")))))))
(DFunDef false "preludeParseCore" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeParseMemo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))))))
(DFunDef false "preludeParseMemo" ((PVar "mid") (PVar "src")) (EBlock (DoLet false false (PVar "slot") (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EVar "preludeParseRuntime") (EVar "preludeParseCore"))) (DoExpr (EMatch (EUnOp "!" (EVar "slot")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "r"))) ((GBool (EBinOp "==" (EVar "k") (EVar "src")))) (EVar "r")) (arm PWild () (EBlock (DoLet false false (PVar "r") (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "slot")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "r"))))) (DoExpr (EVar "r"))))))))
(DTypeSig true "seedPrelude" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "seedPrelude" ((PVar "ctx") (PVar "mid") (PVar "src")) (EMatch (EApp (EApp (EVar "preludeParseMemo") (EVar "mid")) (EVar "src")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PTuple (PVar "decls") PWild)) () (EBlock (DoLet false false (PVar "expSet") (EApp (EApp (EApp (EVar "collectPreludeValues") (EVar "ctx")) (EVar "mid")) (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "addExports") (EVar "ctx")) (EVar "mid")) (EApp (EApp (EApp (EVar "preludeDefEntries") (EVar "expSet")) (EVar "mid")) (EVar "decls")))) (DoExpr (EApp (EVar "fillPrelude") (EVar "ctx")))))))
(DTypeSig true "preludeDefEntries" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "preludeDefEntries" ((PVar "expSet") (PVar "mid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "d") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "preludeDefsOfDecl") (EVar "expSet")) (EVar "mid")) (EVar "d")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "preludeDefsOfDecl" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "preludeDefsOfDecl" ((PVar "expSet") (PVar "mid") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EApp (EApp (EApp (EApp (EVar "valEntry") (EVar "expSet")) (EVar "mid")) (EVar "pub")) (EVar "n"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n"))) true))) (EApp (EApp (EApp (EApp (EVar "valEntry") (EVar "expSet")) (EVar "mid")) (EVar "pub")) (EVar "n"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EApp (EVar "consIf") (EApp (EVar "dataIsPub") (EVar "vis"))) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "preludeVariant") (EVar "mid"))) (EVar "variants")))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false)) (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsCtor")) (EVar "con")))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PCon "True")) (rf "tyAliasName" (PVar "n"))) false)) (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsTy")) (EVar "n")))) (clause ((PCon "DEffect" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EIf (EVar "pub") (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsEffect")) (EVar "n"))) (EListLit))) (clause ((PRec "DInterface" ((rf "pub" None) (rf "name" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EVar "consIf") (EVar "pub")) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (EApp (EApp (EApp (EVar "consIf") (EVar "pub")) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "preludeMethod") (EVar "mid"))) (EVar "methods"))))) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "valEntry" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "valEntry" ((PVar "expSet") (PVar "mid") (PVar "pub") (PVar "n")) (EIf (EBinOp "||" (EVar "pub") (EApp (EApp (EVar "memberOfRaw") (EVar "expSet")) (EVar "n"))) (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EListLit)))
(DTypeSig false "memberOfRaw" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "memberOfRaw" ((PVar "s") (PVar "k")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "k")) (EVar "s"))))
(DTypeSig false "preludeVariant" (TyFun (TyCon "String") (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "preludeVariant" ((PVar "mid") (PCon "Variant" (PVar "cn") PWild)) (EListLit (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))
(DTypeSig false "preludeMethod" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyCon "NameRow"))))
(DFunDef false "preludeMethod" ((PVar "mid") (PVar "m")) (EApp (EApp (EApp (EVar "ownRow") (EVar "mid")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))))
(DTypeSig false "ownRow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "NameRow")))))
(DFunDef false "ownRow" ((PVar "mid") (PVar "ns") (PVar "name")) (EApp (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))))
(DTypeSig false "consIf" (TyFun (TyCon "Bool") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "consIf" ((PCon "False") PWild (PVar "xs")) (EVar "xs"))
(DFunDef false "consIf" ((PCon "True") (PVar "x") (PVar "xs")) (EBinOp "::" (EVar "x") (EVar "xs")))
(DTypeSig true "fillPrelude" (TyFun (TyCon "Ctx") (TyCon "Unit")))
(DFunDef false "fillPrelude" ((PVar "ctx")) (EApp (EApp (EDictApp "each") (EApp (EVar "bindPrelude") (EVar "ctx"))) (EVar "preludeModules")))
(DTypeSig false "bindPrelude" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "bindPrelude" ((PVar "ctx") (PVar "mid")) (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "modExp")) (EVar "mid")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "bindRows") (EVar "ctx")) (EVar "rows")))))
(DTypeSig true "bindRows" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyCon "Unit"))))
(DFunDef false "bindRows" ((PVar "ctx") (PVar "rows")) (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "prelude")) (EApp (EVar "importRowKey") (EVar "row"))) (EFieldAccess (EVar "row") "key")))) (EVar "rows")))
(DTypeSig true "preludeModules" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "preludeModules" () (EListLit (ELit (LString "core")) (ELit (LString "runtime"))))
