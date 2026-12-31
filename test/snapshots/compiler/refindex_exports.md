# META
source_lines=197
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_exports.mdk — what a module exports, its own names and those it
-- re-exports, entered in the tables a later module reads.

import frontend.ast.{UseMember(..), UsePath(..), Decl(..)}
import frontend.visibility.{carriedRows, isSubjectIn}
import hash_map.{HashMap, new as hmNew}
import support.ordmap.{omEmpty, omFromNames, omHasKey}
import support.util.{splitLast}
import tools.refindex_context.{
  Ctx, ScopeWrite(..), scope, NameRow(..), originTable, originIn, membersIn,
  typesIn, ctorsIn, hmGetC, hmSetC, originFor
}
import tools.refindex_defs.{DefEntry(..)}
import tools.refindex_keys.{
  nsVal, nsTy, nsCtor, nsMethod, nsIface, nsEffect, scopeSlot, mkKey, keyModId,
  namespaces, plainNamespaces, joinDotL
}
import tools.refindex_sites.{bareDecl}

-- A module's own declarations enter its scope after its imports and over them, exported
-- or not: they are the nearer rung.
export
addOwnToEnv : Ctx ->
  HashMap String String ->
  HashMap String (List String) ->
  List DefEntry ->
  Unit
addOwnToEnv ctx names clashes xs0 = go xs0
  where
    go [] = ()
    go ((DefEntry ns name key _ _ _) :: rest) =
      let slot = scopeSlot ns name
      hmSetC ctx names slot key
      hmSetC ctx clashes slot []
      go rest

export
registerExports : Ctx -> String -> List DefEntry -> List Decl -> Unit
registerExports ctx mid ownDefs decls =
  registerOwnExports ctx mid ownDefs
  registerReExports ctx mid ownDefs decls

registerOwnExports : Ctx -> String -> List DefEntry -> Unit
registerOwnExports ctx mid xs0 = go xs0
  where
    go [] = ()
    go ((DefEntry ns name key _ pub _) :: rest) =
      whenPub ctx mid ns name key pub
      go rest

whenPub : Ctx -> String -> String -> String -> String -> Bool -> Unit
whenPub ctx mid ns name key True = addExport ctx mid ns name key
whenPub ctx mid ns name key False =
  if isSubjectIn ctx.sibs mid then addPrivate ctx mid ns name key

-- A name a test subject does not export, kept for its sibling: its own private ones and
-- every name it imports.
export
addPrivate : Ctx -> String -> String -> String -> String -> Unit
addPrivate ctx mid ns name originKey = addEntry ctx True mid ns name originKey

-- Module [mid] exports [name], which is [originKey]: entered by name, for an import that
-- names it, and among the module's rows, for a wildcard's.
export
addExport : Ctx -> String -> String -> String -> String -> Unit
addExport ctx mid ns name originKey =
  addEntry ctx False mid ns name originKey
  if ns == nsEffect then scope ctx (EffectLabel mid name originKey)

addTypeOrigin : Ctx -> String -> String -> Unit
addTypeOrigin ctx slot originKey =
  let known = optionOr [] (hmGetC ctx ctx.tyOrigins slot)
  -- Bound: the types of one name one module exports.
  -- lint-disable-next-line rule-list-as-set
  if not (any (== originKey) known) then scope ctx (TypeOrigin slot originKey)

addEntry : Ctx -> Bool -> String -> String -> String -> String -> Unit
addEntry ctx hidden mid ns name originKey =
  let slot = mkKey mid ns name
  let flat = originTable ctx hidden
  -- a module's own declaration is what its name exports, over one it re-exports
  if hmGetC ctx flat slot /= Some slot then
    scope ctx (Origin hidden slot originKey)
  if ns == nsTy then addTypeOrigin ctx slot originKey
  scope ctx (Member hidden mid ns name originKey)

-- The rows [mid]'s `export import`s carry, but for a name the module exports a
-- declaration of its own under.
export
registerReExports : Ctx -> String -> List DefEntry -> List Decl -> Unit
registerReExports ctx mid ownDefs decls = match reExportPaths decls
  [] => ()
  paths =>
    let rowsOf = reExportRows ctx mid
    let slotOf = carriedSlot ctx
    let ownSlot (DefEntry ns name key _ pub _) =
      if pub then Some (slotOf (NameRow ns name key)) else None
    let own = omFromNames (filterMap ownSlot ownDefs) omEmpty
    addExports
      ctx
      mid
      (filter
        (row => not (omHasKey (slotOf row) own))
        (carriedRows slotOf (map slotOf << rowsOf) rowsOf paths))

export
addExports : Ctx -> String -> List NameRow -> Unit
addExports ctx mid rows =
  each ((NameRow ns name key) => addExport ctx mid ns name key) rows

reExportPaths : List Decl -> List UsePath
reExportPaths decls =
  filterMap
    (d => match bareDecl d
      DUse True path _ => Some path
      _ => None)
    decls

-- The name a carried row settles: a value and a method share one namespace, and a
-- type and an interface, both filed under `nsTy`, do not.
carriedSlot : Ctx -> NameRow -> String
carriedSlot ctx (NameRow ns name key) =
  let ifaceKey = mkKey (keyModId key) nsIface name
  let space =
    if ns == nsMethod then
      nsVal
    else if ns == nsTy && isSome (originIn ctx False ifaceKey) then
      nsIface
    else
      ns
  scopeSlot space name

-- The rows an `export import` of [path] carries, in every namespace its
-- source exports the name under.  Only a `T(..)` member carries a constructor.
reExportRows : Ctx -> String -> UsePath -> List NameRow
reExportRows ctx _ (UseName ns) = match splitLast ns
  Some (pre, nm) => exportedRows ctx (joinDotL pre) nm plainNamespaces
  None => []
reExportRows ctx mid (UseGroup srcPath members) =
  flatMap (memberReExports ctx mid (joinDotL srcPath)) members
reExportRows ctx _ (UseWild srcPath) =
  let srcMod = joinDotL srcPath
  surfaceRows ctx srcMod (membersIn ctx False srcMod) []
reExportRows _ _ (UseAlias _ _) = []

memberReExports : Ctx -> String -> String -> UseMember -> List NameRow
memberReExports ctx mid srcMod (UseMember o True _ _) =
  exportedRows ctx srcMod o namespaces ++ typeCtorRows ctx mid srcMod o
memberReExports ctx _ srcMod (UseMember o False _ _) =
  exportedRows ctx srcMod o plainNamespaces

exportedRows : Ctx -> String -> String -> List String -> List NameRow
exportedRows ctx srcMod o =
  filterMap (ns => map (NameRow ns o) (originIn ctx False (mkKey srcMod ns o)))

-- What a wildcard import of [mid] binds, from the rows it exports and, for its test
-- sibling, the rows [hidden] it keeps to itself: its own declaration of a name settles
-- the name in its namespace (docs/spec/SHADOW-SEMANTICS.md L10(a)).  Two methods both
-- stay, unless the other came by an import the module does not re-export.
export
surfaceRows : Ctx -> String -> List NameRow -> List NameRow -> List NameRow
surfaceRows ctx mid exported hidden =
  let keys = hmNew ()
  each (r => hmSetC ctx keys r.key ()) exported
  each (r => hmSetC ctx keys r.key ()) hidden
  let holds m ns name = isSome (hmGetC ctx keys (mkKey m ns name))
  -- An interface's name is filed under `nsTy` too, and there an interface and a type
  -- do not hide each other.
  let kept hidesMethod (NameRow ns name key) =
    let own space = holds mid space name
    key == mkKey mid ns name
      || not (if ns == nsMethod then
        own nsVal || hidesMethod && own nsMethod
      else if ns == nsVal then
        own nsVal || own nsMethod
      else if ns == nsTy then
        own nsTy && own nsIface == holds (keyModId key) nsIface name
      else
        own ns)
  filter (kept False) exported ++ filter (kept True) hidden

-- The constructors `o(..)` brings from [srcMod] as importer [me] reads it: those of the
-- type the name denotes there, a constructor of another declaration under one of their
-- spellings left out.
export
typeCtorRows : Ctx -> String -> String -> String -> List NameRow
typeCtorRows ctx me srcMod o
  | isNone (originFor ctx me srcMod nsTy o) = []
  | otherwise =
    let slot = mkKey srcMod nsTy o
    let types = typesIn ctx slot
    let named = if any (== slot) types then [slot] else types
    let homes = map keyModId named
    let rowOf c = do
      key <- originFor ctx me srcMod nsCtor c
      if elem (keyModId key) homes then Some (NameRow nsCtor c key) else None
    filterMap rowOf (flatMap (ctorsIn ctx) named)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "UseMember" true) (mem "UsePath" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "carriedRows" false) (mem "isSubjectIn" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew"))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitLast" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "ScopeWrite" true) (mem "scope" false) (mem "NameRow" true) (mem "originTable" false) (mem "originIn" false) (mem "membersIn" false) (mem "typesIn" false) (mem "ctorsIn" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "originFor" false))))
(DUse false (UseGroup ("tools" "refindex_defs") ((mem "DefEntry" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsMethod" false) (mem "nsIface" false) (mem "nsEffect" false) (mem "scopeSlot" false) (mem "mkKey" false) (mem "keyModId" false) (mem "namespaces" false) (mem "plainNamespaces" false) (mem "joinDotL" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "bareDecl" false))))
(DTypeSig true "addOwnToEnv" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyCon "Unit"))))))
(DFunDef false "addOwnToEnv" ((PVar "ctx") (PVar "names") (PVar "clashes") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "names")) (EVar "slot")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "clashes")) (EVar "slot")) (EListLit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "registerExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "registerExports" ((PVar "ctx") (PVar "mid") (PVar "ownDefs") (PVar "decls")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "registerOwnExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerReExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs")) (EVar "decls")))))
(DTypeSig false "registerOwnExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyCon "Unit")))))
(DFunDef false "registerOwnExports" ((PVar "ctx") (PVar "mid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild (PVar "pub") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whenPub") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")) (EVar "pub"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "whenPub" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Unit"))))))))
(DFunDef false "whenPub" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key") (PCon "True")) (EApp (EApp (EApp (EApp (EApp (EVar "addExport") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")))
(DFunDef false "whenPub" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key") (PCon "False")) (EIf (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EVar "ctx") "sibs")) (EVar "mid")) (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")) (ELit LUnit)))
(DTypeSig true "addPrivate" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "addPrivate" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEntry") (EVar "ctx")) (EVar "True")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey")))
(DTypeSig true "addExport" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "addExport" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEntry") (EVar "ctx")) (EVar "False")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey"))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsEffect")) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EVar "EffectLabel") (EVar "mid")) (EVar "name")) (EVar "originKey"))) (ELit LUnit)))))
(DTypeSig false "addTypeOrigin" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "addTypeOrigin" ((PVar "ctx") (PVar "slot") (PVar "originKey")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "originKey")))) (EVar "known"))) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeOrigin") (EVar "slot")) (EVar "originKey"))) (ELit LUnit)))))
(DTypeSig false "addEntry" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "addEntry" ((PVar "ctx") (PVar "hidden") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (DoLet false false (PVar "flat") (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "flat")) (EVar "slot")) (EApp (EVar "Some") (EVar "slot"))) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EVar "Origin") (EVar "hidden")) (EVar "slot")) (EVar "originKey"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EApp (EApp (EVar "addTypeOrigin") (EVar "ctx")) (EVar "slot")) (EVar "originKey")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EApp (EApp (EVar "Member") (EVar "hidden")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey"))))))
(DTypeSig true "registerReExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "registerReExports" ((PVar "ctx") (PVar "mid") (PVar "ownDefs") (PVar "decls")) (EMatch (EApp (EVar "reExportPaths") (EVar "decls")) (arm (PList) () (ELit LUnit)) (arm (PVar "paths") () (EBlock (DoLet false false (PVar "rowsOf") (EApp (EApp (EVar "reExportRows") (EVar "ctx")) (EVar "mid"))) (DoLet false false (PVar "slotOf") (EApp (EVar "carriedSlot") (EVar "ctx"))) (DoLet false true (PVar "ownSlot") (ELam ((PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild (PVar "pub") PWild)) (EIf (EVar "pub") (EApp (EVar "Some") (EApp (EVar "slotOf") (EApp (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "name")) (EVar "key")))) (EVar "None")))) (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "ownSlot")) (EVar "ownDefs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "addExports") (EVar "ctx")) (EVar "mid")) (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "slotOf") (EVar "row"))) (EVar "own"))))) (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "slotOf")) (EBinOp "<<" (EApp (EVar "map") (EVar "slotOf")) (EVar "rowsOf"))) (EVar "rowsOf")) (EVar "paths")))))))))
(DTypeSig true "addExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyCon "Unit")))))
(DFunDef false "addExports" ((PVar "ctx") (PVar "mid") (PVar "rows")) (EApp (EApp (EVar "each") (ELam ((PCon "NameRow" (PVar "ns") (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EApp (EVar "addExport") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")))) (EVar "rows")))
(DTypeSig false "reExportPaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "reExportPaths" ((PVar "decls")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PCon "True") (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))) (EVar "decls")))
(DTypeSig false "carriedSlot" (TyFun (TyCon "Ctx") (TyFun (TyCon "NameRow") (TyCon "String"))))
(DFunDef false "carriedSlot" ((PVar "ctx") (PCon "NameRow" (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "ifaceKey") (EApp (EApp (EApp (EVar "mkKey") (EApp (EVar "keyModId") (EVar "key"))) (EVar "nsIface")) (EVar "name"))) (DoLet false false (PVar "space") (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EVar "nsVal") (EIf (EBinOp "&&" (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EVar "ifaceKey")))) (EVar "nsIface") (EVar "ns")))) (DoExpr (EApp (EApp (EVar "scopeSlot") (EVar "space")) (EVar "name")))))
(DTypeSig false "reExportRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "reExportRows" ((PVar "ctx") PWild (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLast") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EVar "plainNamespaces"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "reExportRows" ((PVar "ctx") (PVar "mid") (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "memberReExports") (EVar "ctx")) (EVar "mid")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "reExportRows" ((PVar "ctx") PWild (PCon "UseWild" (PVar "srcPath"))) (EBlock (DoLet false false (PVar "srcMod") (EApp (EVar "joinDotL") (EVar "srcPath"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "surfaceRows") (EVar "ctx")) (EVar "srcMod")) (EApp (EApp (EApp (EVar "membersIn") (EVar "ctx")) (EVar "False")) (EVar "srcMod"))) (EListLit)))))
(DFunDef false "reExportRows" (PWild PWild (PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "memberReExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "memberReExports" ((PVar "ctx") (PVar "mid") (PVar "srcMod") (PCon "UseMember" (PVar "o") (PCon "True") PWild PWild)) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EVar "srcMod")) (EVar "o")) (EVar "namespaces")) (EApp (EApp (EApp (EApp (EVar "typeCtorRows") (EVar "ctx")) (EVar "mid")) (EVar "srcMod")) (EVar "o"))))
(DFunDef false "memberReExports" ((PVar "ctx") PWild (PVar "srcMod") (PCon "UseMember" (PVar "o") (PCon "False") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EVar "srcMod")) (EVar "o")) (EVar "plainNamespaces")))
(DTypeSig false "exportedRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "exportedRows" ((PVar "ctx") (PVar "srcMod") (PVar "o")) (EApp (EVar "filterMap") (ELam ((PVar "ns")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "o"))) (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "ns")) (EVar "o")))))))
(DTypeSig true "surfaceRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "surfaceRows" ((PVar "ctx") (PVar "mid") (PVar "exported") (PVar "hidden")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "keys")) (EFieldAccess (EVar "r") "key")) (ELit LUnit)))) (EVar "exported"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "keys")) (EFieldAccess (EVar "r") "key")) (ELit LUnit)))) (EVar "hidden"))) (DoLet false true (PVar "holds") (ELam ((PVar "m")) (ELam ((PVar "ns")) (ELam ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "keys")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "ns")) (EVar "name")))))))) (DoLet false true (PVar "kept") (ELam ((PVar "hidesMethod")) (ELam ((PCon "NameRow" (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "space")) (EApp (EApp (EApp (EVar "holds") (EVar "mid")) (EVar "space")) (EVar "name")))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "key") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (EApp (EVar "not") (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EBinOp "||" (EApp (EVar "own") (EVar "nsVal")) (EBinOp "&&" (EVar "hidesMethod") (EApp (EVar "own") (EVar "nsMethod")))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsVal")) (EBinOp "||" (EApp (EVar "own") (EVar "nsVal")) (EApp (EVar "own") (EVar "nsMethod"))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EBinOp "&&" (EApp (EVar "own") (EVar "nsTy")) (EBinOp "==" (EApp (EVar "own") (EVar "nsIface")) (EApp (EApp (EApp (EVar "holds") (EApp (EVar "keyModId") (EVar "key"))) (EVar "nsIface")) (EVar "name")))) (EApp (EVar "own") (EVar "ns")))))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filter") (EApp (EVar "kept") (EVar "False"))) (EVar "exported")) (EApp (EApp (EVar "filter") (EApp (EVar "kept") (EVar "True"))) (EVar "hidden"))))))
(DTypeSig true "typeCtorRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "typeCtorRows" ((PVar "ctx") (PVar "me") (PVar "srcMod") (PVar "o")) (EIf (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "nsTy")) (EVar "o"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "nsTy")) (EVar "o"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "typesIn") (EVar "ctx")) (EVar "slot"))) (DoLet false false (PVar "named") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "slot")))) (EVar "types")) (EListLit (EVar "slot")) (EVar "types"))) (DoLet false false (PVar "homes") (EApp (EApp (EVar "map") (EVar "keyModId")) (EVar "named"))) (DoLet false true (PVar "rowOf") (ELam ((PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "nsCtor")) (EVar "c"))) (ELam ((PVar "key")) (EIf (EApp (EApp (EVar "elem") (EApp (EVar "keyModId") (EVar "key"))) (EVar "homes")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "NameRow") (EVar "nsCtor")) (EVar "c")) (EVar "key"))) (EVar "None")))))) (DoExpr (EApp (EApp (EVar "filterMap") (EVar "rowOf")) (EApp (EApp (EVar "flatMap") (EApp (EVar "ctorsIn") (EVar "ctx"))) (EVar "named"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "UseMember" true) (mem "UsePath" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "carriedRows" false) (mem "isSubjectIn" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew"))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitLast" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "ScopeWrite" true) (mem "scope" false) (mem "NameRow" true) (mem "originTable" false) (mem "originIn" false) (mem "membersIn" false) (mem "typesIn" false) (mem "ctorsIn" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "originFor" false))))
(DUse false (UseGroup ("tools" "refindex_defs") ((mem "DefEntry" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsMethod" false) (mem "nsIface" false) (mem "nsEffect" false) (mem "scopeSlot" false) (mem "mkKey" false) (mem "keyModId" false) (mem "namespaces" false) (mem "plainNamespaces" false) (mem "joinDotL" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "bareDecl" false))))
(DTypeSig true "addOwnToEnv" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyCon "Unit"))))))
(DFunDef false "addOwnToEnv" ((PVar "ctx") (PVar "names") (PVar "clashes") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "names")) (EVar "slot")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "clashes")) (EVar "slot")) (EListLit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "registerExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "registerExports" ((PVar "ctx") (PVar "mid") (PVar "ownDefs") (PVar "decls")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "registerOwnExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerReExports") (EVar "ctx")) (EVar "mid")) (EVar "ownDefs")) (EVar "decls")))))
(DTypeSig false "registerOwnExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyCon "Unit")))))
(DFunDef false "registerOwnExports" ((PVar "ctx") (PVar "mid") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild (PVar "pub") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whenPub") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")) (EVar "pub"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "whenPub" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Unit"))))))))
(DFunDef false "whenPub" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key") (PCon "True")) (EApp (EApp (EApp (EApp (EApp (EVar "addExport") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")))
(DFunDef false "whenPub" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "key") (PCon "False")) (EIf (EApp (EApp (EVar "isSubjectIn") (EFieldAccess (EVar "ctx") "sibs")) (EVar "mid")) (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")) (ELit LUnit)))
(DTypeSig true "addPrivate" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "addPrivate" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEntry") (EVar "ctx")) (EVar "True")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey")))
(DTypeSig true "addExport" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "addExport" ((PVar "ctx") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addEntry") (EVar "ctx")) (EVar "False")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey"))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsEffect")) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EVar "EffectLabel") (EVar "mid")) (EVar "name")) (EVar "originKey"))) (ELit LUnit)))))
(DTypeSig false "addTypeOrigin" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "addTypeOrigin" ((PVar "ctx") (PVar "slot") (PVar "originKey")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EFieldAccess (EVar "ctx") "tyOrigins")) (EVar "slot")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "originKey")))) (EVar "known"))) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeOrigin") (EVar "slot")) (EVar "originKey"))) (ELit LUnit)))))
(DTypeSig false "addEntry" (TyFun (TyCon "Ctx") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "addEntry" ((PVar "ctx") (PVar "hidden") (PVar "mid") (PVar "ns") (PVar "name") (PVar "originKey")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (DoLet false false (PVar "flat") (EApp (EApp (EVar "originTable") (EVar "ctx")) (EVar "hidden"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EDictApp "flat")) (EVar "slot")) (EApp (EVar "Some") (EVar "slot"))) (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EVar "Origin") (EVar "hidden")) (EVar "slot")) (EVar "originKey"))) (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EApp (EApp (EVar "addTypeOrigin") (EVar "ctx")) (EVar "slot")) (EVar "originKey")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EApp (EApp (EApp (EVar "Member") (EVar "hidden")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "originKey"))))))
(DTypeSig true "registerReExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DefEntry")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "registerReExports" ((PVar "ctx") (PVar "mid") (PVar "ownDefs") (PVar "decls")) (EMatch (EApp (EVar "reExportPaths") (EVar "decls")) (arm (PList) () (ELit LUnit)) (arm (PVar "paths") () (EBlock (DoLet false false (PVar "rowsOf") (EApp (EApp (EVar "reExportRows") (EVar "ctx")) (EVar "mid"))) (DoLet false false (PVar "slotOf") (EApp (EVar "carriedSlot") (EVar "ctx"))) (DoLet false true (PVar "ownSlot") (ELam ((PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") PWild (PVar "pub") PWild)) (EIf (EVar "pub") (EApp (EVar "Some") (EApp (EVar "slotOf") (EApp (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "name")) (EVar "key")))) (EVar "None")))) (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "ownSlot")) (EVar "ownDefs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "addExports") (EVar "ctx")) (EVar "mid")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "slotOf") (EVar "row"))) (EVar "own"))))) (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "slotOf")) (EBinOp "<<" (EApp (EMethodRef "map") (EVar "slotOf")) (EVar "rowsOf"))) (EVar "rowsOf")) (EVar "paths")))))))))
(DTypeSig true "addExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyCon "Unit")))))
(DFunDef false "addExports" ((PVar "ctx") (PVar "mid") (PVar "rows")) (EApp (EApp (EDictApp "each") (ELam ((PCon "NameRow" (PVar "ns") (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EApp (EVar "addExport") (EVar "ctx")) (EVar "mid")) (EVar "ns")) (EVar "name")) (EVar "key")))) (EVar "rows")))
(DTypeSig false "reExportPaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "reExportPaths" ((PVar "decls")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PCon "True") (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))) (EVar "decls")))
(DTypeSig false "carriedSlot" (TyFun (TyCon "Ctx") (TyFun (TyCon "NameRow") (TyCon "String"))))
(DFunDef false "carriedSlot" ((PVar "ctx") (PCon "NameRow" (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "ifaceKey") (EApp (EApp (EApp (EVar "mkKey") (EApp (EVar "keyModId") (EVar "key"))) (EVar "nsIface")) (EVar "name"))) (DoLet false false (PVar "space") (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EVar "nsVal") (EIf (EBinOp "&&" (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EVar "ifaceKey")))) (EVar "nsIface") (EVar "ns")))) (DoExpr (EApp (EApp (EVar "scopeSlot") (EVar "space")) (EVar "name")))))
(DTypeSig false "reExportRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "reExportRows" ((PVar "ctx") PWild (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLast") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EVar "plainNamespaces"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "reExportRows" ((PVar "ctx") (PVar "mid") (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "memberReExports") (EVar "ctx")) (EVar "mid")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "reExportRows" ((PVar "ctx") PWild (PCon "UseWild" (PVar "srcPath"))) (EBlock (DoLet false false (PVar "srcMod") (EApp (EVar "joinDotL") (EVar "srcPath"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "surfaceRows") (EVar "ctx")) (EVar "srcMod")) (EApp (EApp (EApp (EVar "membersIn") (EVar "ctx")) (EVar "False")) (EVar "srcMod"))) (EListLit)))))
(DFunDef false "reExportRows" (PWild PWild (PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "memberReExports" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "memberReExports" ((PVar "ctx") (PVar "mid") (PVar "srcMod") (PCon "UseMember" (PVar "o") (PCon "True") PWild PWild)) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EVar "srcMod")) (EVar "o")) (EVar "namespaces")) (EApp (EApp (EApp (EApp (EVar "typeCtorRows") (EVar "ctx")) (EVar "mid")) (EVar "srcMod")) (EVar "o"))))
(DFunDef false "memberReExports" ((PVar "ctx") PWild (PVar "srcMod") (PCon "UseMember" (PVar "o") (PCon "False") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "exportedRows") (EVar "ctx")) (EVar "srcMod")) (EVar "o")) (EVar "plainNamespaces")))
(DTypeSig false "exportedRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "exportedRows" ((PVar "ctx") (PVar "srcMod") (PVar "o")) (EApp (EMethodRef "filterMap") (ELam ((PVar "ns")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "o"))) (EApp (EApp (EApp (EVar "originIn") (EVar "ctx")) (EVar "False")) (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "ns")) (EVar "o")))))))
(DTypeSig true "surfaceRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "surfaceRows" ((PVar "ctx") (PVar "mid") (PVar "exported") (PVar "hidden")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "keys")) (EFieldAccess (EVar "r") "key")) (ELit LUnit)))) (EVar "exported"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "keys")) (EFieldAccess (EVar "r") "key")) (ELit LUnit)))) (EVar "hidden"))) (DoLet false true (PVar "holds") (ELam ((PVar "m")) (ELam ((PVar "ns")) (ELam ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "keys")) (EApp (EApp (EApp (EVar "mkKey") (EVar "m")) (EVar "ns")) (EVar "name")))))))) (DoLet false true (PVar "kept") (ELam ((PVar "hidesMethod")) (ELam ((PCon "NameRow" (PVar "ns") (PVar "name") (PVar "key"))) (EBlock (DoLet false true (PVar "own") (ELam ((PVar "space")) (EApp (EApp (EApp (EVar "holds") (EVar "mid")) (EVar "space")) (EVar "name")))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "key") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (EApp (EVar "not") (EIf (EBinOp "==" (EVar "ns") (EVar "nsMethod")) (EBinOp "||" (EApp (EVar "own") (EVar "nsVal")) (EBinOp "&&" (EVar "hidesMethod") (EApp (EVar "own") (EVar "nsMethod")))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsVal")) (EBinOp "||" (EApp (EVar "own") (EVar "nsVal")) (EApp (EVar "own") (EVar "nsMethod"))) (EIf (EBinOp "==" (EVar "ns") (EVar "nsTy")) (EBinOp "&&" (EApp (EVar "own") (EVar "nsTy")) (EBinOp "==" (EApp (EVar "own") (EVar "nsIface")) (EApp (EApp (EApp (EVar "holds") (EApp (EVar "keyModId") (EVar "key"))) (EVar "nsIface")) (EVar "name")))) (EApp (EVar "own") (EVar "ns")))))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EApp (EVar "kept") (EVar "False"))) (EVar "exported")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "kept") (EVar "True"))) (EVar "hidden"))))))
(DTypeSig true "typeCtorRows" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "typeCtorRows" ((PVar "ctx") (PVar "me") (PVar "srcMod") (PVar "o")) (EIf (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "nsTy")) (EVar "o"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EApp (EVar "mkKey") (EVar "srcMod")) (EVar "nsTy")) (EVar "o"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "typesIn") (EVar "ctx")) (EVar "slot"))) (DoLet false false (PVar "named") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "slot")))) (EVar "types")) (EListLit (EVar "slot")) (EVar "types"))) (DoLet false false (PVar "homes") (EApp (EApp (EMethodRef "map") (EVar "keyModId")) (EVar "named"))) (DoLet false true (PVar "rowOf") (ELam ((PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EVar "ctx")) (EVar "me")) (EVar "srcMod")) (EVar "nsCtor")) (EVar "c"))) (ELam ((PVar "key")) (EIf (EApp (EApp (EDictApp "elem") (EApp (EVar "keyModId") (EVar "key"))) (EVar "homes")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "NameRow") (EVar "nsCtor")) (EVar "c")) (EVar "key"))) (EVar "None")))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EVar "rowOf")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ctorsIn") (EVar "ctx"))) (EVar "named"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
