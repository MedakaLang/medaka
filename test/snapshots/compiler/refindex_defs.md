# META
source_lines=349
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_defs.mdk — the names the declarations of a module declare, each with
-- its place, its owner and whether it is exported.

import frontend.ast.{
  variantName, Loc, LetBind(..), IfaceMethod, DataVis(..), Field(..),
  ConPayload(..), Variant(..), Decl(..), ExternDecl(..)
}
import frontend.parser.{DeclPos, declPosLine, declPosEndLine}
import hash_map.{HashMap, new as hmNew}
import list.{drop, take}
import tools.refindex_context.{Ctx, ScopeWrite(..), scope, bump, hmGetC, hmSetC}
import tools.refindex_data.{DeclForm(..), Declared(..)}
import tools.refindex_keys.{
  nsVal, nsTy, nsCtor, nsField, nsMethod, nsIface, nsEffect, mkKey
}
import tools.refindex_record.{recordDef, pushDef}
import tools.refindex_sites.{
  withUri, letBindSite, ifName, bareDecl, isInterface, nameLocOf, childLocsOf,
  childLocOr
}

-- One declared name: its namespace, the name, its key, its place, whether it is exported
-- and whether the place is the name's own token rather than its declaration's name.
public export data DefEntry = DefEntry String String String Loc Bool Bool

export
collectDefs : Ctx ->
  HashMap String Unit ->
  String ->
  String ->
  List (Decl, DeclPos) ->
  List DefEntry
collectDefs ctx expSet mid uri xs0 = go xs0
  where
    go [] = []
    go ((d, p) :: rest) =
      let loc = nameLocOf uri p
      let entries = defsOfDecl ctx expSet mid uri d loc p
      let site = Declared {
        dcKey = "",
        dcNs = nsVal,
        dcName = "",
        dcModule = mid,
        dcOwner = declOwner d,
        dcUri = uri,
        dcLoc = loc,
        dcExact = True,
        dcPublic = False,
        dcForm = FormSignature,
        dcFirst = declPosLine p,
        dcLast = declPosEndLine p,
      }
      declareSignature ctx expSet site d
      each (declareEntry ctx site (isInterface d)) entries
      entries ++ go rest

declareSignature : Ctx -> HashMap String Unit -> Declared -> Decl -> Unit
declareSignature ctx expSet site d = match bareDecl d
  DTypeSig pub n _ _ => declare ctx { site |
    dcKey = mkKey site.dcModule nsVal n,
    dcName = n,
    dcPublic = valuePub ctx expSet pub n,
  }
  _ => ()

-- An interface's `nsIface` entry repeats its `nsTy` one, so it is no declaration.
declareEntry : Ctx -> Declared -> Bool -> DefEntry -> Unit
declareEntry ctx site iface (DefEntry ns name key loc pub exact) =
  if ns /= nsIface then
    declare ctx { site |
      dcKey = key,
      dcNs = ns,
      dcName = name,
      dcOwner = if isMember ns then site.dcOwner else None,
      dcLoc = loc,
      dcExact = exact,
      dcPublic = pub,
      dcForm = if iface && ns == nsTy then FormInterface else FormPlain,
    }

declare : Ctx -> Declared -> Unit
declare ctx row =
  bump ctx
  ctx.declared := row :: !ctx.declared

isMember : String -> Bool
isMember ns = ns == nsCtor || ns == nsField || ns == nsMethod

declOwner : Decl -> Option String
declOwner d = match bareDecl d
  DData { dataName, ... } => Some dataName
  DNewtype { newtypeName, ... } => Some newtypeName
  DInterface { name, methods = _, ... } => Some name
  _ => None

-- Whether a value is exported: `export` may stand at its signature alone, so a definition
-- without it is exported when the name is among the exported values [expSet].
valuePub : Ctx -> HashMap String Unit -> Bool -> String -> Bool
valuePub _ _ True _ = True
valuePub ctx expSet False n = isSome (hmGetC ctx expSet n)

-- names this module exports as VALUES (via sig, def, extern, or let-group).
collectExportedValues : Ctx -> List Decl -> HashMap String Unit
collectExportedValues ctx decls =
  let s = hmNew ()
  collectExpValGo ctx s decls
  s

-- `collectExportedValues`, but `runtime` gives every program its externs, exported
-- or not.
export
collectPreludeValues : Ctx -> String -> List Decl -> HashMap String Unit
collectPreludeValues ctx mid decls =
  let s = collectExportedValues ctx decls
  if mid == "runtime" then each (noteExtern ctx s) decls
  s

noteExtern : Ctx -> HashMap String Unit -> Decl -> Unit
noteExtern ctx s d = match bareDecl d
  DExtern (ExternDecl { edName, ... }) => hmSetC ctx s edName ()
  _ => ()

collectExpValGo : Ctx -> HashMap String Unit -> List Decl -> Unit
collectExpValGo ctx s xs0 = go xs0
  where
    go [] = ()
    go ((DTypeSig True n _ _) :: rest) =
      hmSetC ctx s n ()
      go rest
    go ((DFunDef True n _ _ _ _) :: rest) =
      hmSetC ctx s n ()
      go rest
    go ((DExtern (ExternDecl { edPub = True, edName = n, ... })) :: rest) =
      hmSetC ctx s n ()
      go rest
    go ((DLetGroup True binds) :: rest) =
      collectLetNames ctx s binds
      go rest
    go ((DAttrib _ inner) :: rest) = go (inner :: rest)
    go (_ :: rest) = go rest

collectLetNames : Ctx -> HashMap String Unit -> List LetBind -> Unit
collectLetNames ctx s xs0 = go xs0
  where
    go [] = ()
    go ((LetBind n _ _ _) :: rest) =
      hmSetC ctx s n ()
      go rest

-- Record every def entry for one decl into `defs`/`occ` and return them (for the
-- module's own env + export tables).  A constructor, a short-form record's field and an
-- interface method sit at their own tokens (`declPosChildLocs`).  Where the parser
-- pins none, the entry carries the declaration's name `Loc` and records no occurrence
-- there, so that name keeps one binder.
defsOfDecl : Ctx ->
  HashMap String Unit ->
  String ->
  String ->
  Decl ->
  Loc ->
  DeclPos ->
  List DefEntry
defsOfDecl ctx expSet mid uri arg40 loc p = go arg40
  where
    go (DFunDef pub n _ _ _ _) = [
      emitDef
        ctx
        uri
        (DefEntry
          nsVal
          n
          (mkKey mid nsVal n)
          loc
          (valuePub ctx expSet pub n)
          True),
    ]
    go (DExtern (ExternDecl { edPub = pub, edName = n, ... })) = [
      emitDef
        ctx
        uri
        (DefEntry
          nsVal
          n
          (mkKey mid nsVal n)
          loc
          (valuePub ctx expSet pub n)
          True),
    ]
    go (DTypeSig _ _ _ _) = []
    go (DLetGroup pub binds) =
      map (letGroupDef ctx expSet mid uri loc pub) binds
    go (DData { dataVis = vis, dataName = n, dataCtors = variants }) =
      let tyDef =
        emitDef
          ctx
          uri
          (DefEntry nsTy n (mkKey mid nsTy n) loc (dataIsPub vis) True)
      scope ctx (TypeCtors (mkKey mid nsTy n) (map variantName variants))
      tyDef
        :: variantDefs
          ctx
          mid
          uri
          loc
          (ctorsPub vis)
          variants
          (childLocsOf uri p)
    go (DNewtype { newtypePub = pub, newtypeName = n, newtypeCtor = con }) =
      let tyDef =
        emitDef ctx uri (DefEntry nsTy n (mkKey mid nsTy n) loc pub True)
      scope ctx (TypeCtors (mkKey mid nsTy n) [con])
      -- the constructor stays in its module (docs/spec/SYNTAX.md § Modules)
      let site = childSite (childLocsOf uri p)
      [tyDef, memberDef ctx mid uri loc False nsCtor con site]
    go (DTypeAlias { tyAliasPub = pub, tyAliasName = n }) =
      [emitDef ctx uri (DefEntry nsTy n (mkKey mid nsTy n) loc pub True)]
    go (DEffect pub n _ _ _ _) = [
      emitDef ctx uri (DefEntry nsEffect n (mkKey mid nsEffect n) loc pub True),
    ]
    go (DInterface { pub, name, methods, ... }) =
      let tyDef =
        emitDef ctx uri (DefEntry nsTy name (mkKey mid nsTy name) loc pub True)
      -- env/export-only: NOT `emitDef`, so no second binder lands on `name`'s span.
      let ifaceDef = DefEntry nsIface name (mkKey mid nsIface name) loc pub True
      scope
        ctx
        (InterfaceMethods
          (mkKey mid nsIface name)
          (map (m => (ifName m, mkKey mid nsMethod (ifName m))) methods))
      tyDef
        :: ifaceDef
        :: methodDefs ctx mid uri loc pub methods (childLocsOf uri p)
    go (DImpl { ... }) = []
    go (DAttrib _ inner) = go inner
    go _ = []

letGroupDef : Ctx ->
  HashMap String Unit ->
  String ->
  String ->
  Loc ->
  Bool ->
  LetBind ->
  DefEntry
letGroupDef ctx expSet mid uri fallback pub b =
  let (n, loc) = letBindSite fallback b
  emitDef
    ctx
    uri
    (DefEntry
      nsVal
      n
      (mkKey mid nsVal n)
      (withUri uri loc)
      (valuePub ctx expSet pub n)
      True)

-- [locs] is the declaration's `declPosChildLocs`: one token per constructor, or, for a
-- short-form record `data X = { … }`, one per field.
variantDefs : Ctx ->
  String ->
  String ->
  Loc ->
  Bool ->
  List Variant ->
  List (Option Loc) ->
  List DefEntry
variantDefs ctx mid uri loc pub variants locs0 = go variants locs0
  where
    def ns name site = memberDef ctx mid uri loc pub ns name site
    go [] _ = []
    go ((Variant cn (ConNamed fields True)) :: rest) locs =
      let n = length fields
      scope ctx (RecordCtor (mkKey mid nsCtor cn))
      def nsCtor cn None
        :: zipFields fields (take n locs) ++ go rest (drop n locs)
    go ((Variant cn (ConNamed fields False)) :: rest) locs =
      scope ctx (RecordCtor (mkKey mid nsCtor cn))
      def nsCtor cn (childSite locs)
        :: zipFields fields [] ++ go rest (drop 1 locs)
    go ((Variant cn (ConPos _)) :: rest) locs =
      def nsCtor cn (childSite locs) :: go rest (drop 1 locs)
    zipFields [] _ = []
    zipFields ((Field f _) :: fs) [] = def nsField f None :: zipFields fs []
    zipFields ((Field f _) :: fs) (l :: ls) = def nsField f l :: zipFields fs ls

childSite : List (Option Loc) -> Option Loc
childSite (l :: _) = l
childSite [] = None

-- the entry of a constructor, field or method at its own token [site], or at its
-- declaration's name [loc] when the parser pinned none.
memberDef : Ctx ->
  String ->
  String ->
  Loc ->
  Bool ->
  String ->
  String ->
  Option Loc ->
  DefEntry
memberDef ctx mid uri loc pub ns name site =
  emitDef
    ctx
    uri
    (DefEntry
      ns
      name
      (mkKey mid ns name)
      (childLocOr loc site)
      pub
      (isSome site))

-- An interface's methods, each at its own token.  The parser gives one `IfaceMethod` a
-- line of the body, a default a line of its own, and one place a line in the same order,
-- so a method with a default has two sites under one key.  A line with no place given has
-- the interface's name's.
methodDefs : Ctx ->
  String ->
  String ->
  Loc ->
  Bool ->
  List IfaceMethod ->
  List (Option Loc) ->
  List DefEntry
-- Bound: a where-local go would take seven parameters and captures, past the lambda-lift
-- cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
methodDefs _ _ _ _ _ [] _ = []
methodDefs ctx mid uri loc pub (m :: ms) [] =
  memberDef ctx mid uri loc pub nsMethod (ifName m) None
    :: methodDefs ctx mid uri loc pub ms []
methodDefs ctx mid uri loc pub (m :: ms) (c :: cs) =
  memberDef ctx mid uri loc pub nsMethod (ifName m) c
    :: methodDefs ctx mid uri loc pub ms cs

emitDef : Ctx -> String -> DefEntry -> DefEntry
emitDef ctx uri (d@(DefEntry _ _ key loc _ exact)) =
  if exact then recordDef ctx key uri loc else pushDef ctx key uri loc
  d

export
dataIsPub : DataVis -> Bool
dataIsPub VisPrivate = False
dataIsPub _ = True

ctorsPub : DataVis -> Bool
ctorsPub VisPublic = True
ctorsPub _ = False
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "variantName" false) (mem "Loc" false) (mem "LetBind" true) (mem "IfaceMethod" false) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "ScopeWrite" true) (mem "scope" false) (mem "bump" false) (mem "hmGetC" false) (mem "hmSetC" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "DeclForm" true) (mem "Declared" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsField" false) (mem "nsMethod" false) (mem "nsIface" false) (mem "nsEffect" false) (mem "mkKey" false))))
(DUse false (UseGroup ("tools" "refindex_record") ((mem "recordDef" false) (mem "pushDef" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "withUri" false) (mem "letBindSite" false) (mem "ifName" false) (mem "bareDecl" false) (mem "isInterface" false) (mem "nameLocOf" false) (mem "childLocsOf" false) (mem "childLocOr" false))))
(DData Public "DefEntry" () ((variant "DefEntry" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Loc") (TyCon "Bool") (TyCon "Bool")))) ())
(DTypeSig true "collectDefs" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))
(DFunDef false "collectDefs" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EVar "uri")) (EVar "p"))) (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defsOfDecl") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoLet false false (PVar "site") (ERecordCreate "Declared" ((fa "dcKey" (ELit (LString ""))) (fa "dcNs" (EVar "nsVal")) (fa "dcName" (ELit (LString ""))) (fa "dcModule" (EVar "mid")) (fa "dcOwner" (EApp (EVar "declOwner") (EVar "d"))) (fa "dcUri" (EVar "uri")) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "True")) (fa "dcPublic" (EVar "False")) (fa "dcForm" (EVar "FormSignature")) (fa "dcFirst" (EApp (EVar "declPosLine") (EVar "p"))) (fa "dcLast" (EApp (EVar "declPosEndLine") (EVar "p")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "declareSignature") (EVar "ctx")) (EVar "expSet")) (EVar "site")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "declareEntry") (EVar "ctx")) (EVar "site")) (EApp (EVar "isInterface") (EVar "d")))) (EVar "entries"))) (DoExpr (EBinOp "++" (EVar "entries") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "declareSignature" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Declared") (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "declareSignature" ((PVar "ctx") (PVar "expSet") (PVar "site") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" (PVar "pub") (PVar "n") PWild PWild) () (EApp (EApp (EVar "declare") (EVar "ctx")) (ERecordUpdate (EVar "site") ((fa "dcKey" (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "site") "dcModule")) (EVar "nsVal")) (EVar "n"))) (fa "dcName" (EVar "n")) (fa "dcPublic" (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "declareEntry" (TyFun (TyCon "Ctx") (TyFun (TyCon "Declared") (TyFun (TyCon "Bool") (TyFun (TyCon "DefEntry") (TyCon "Unit"))))))
(DFunDef false "declareEntry" ((PVar "ctx") (PVar "site") (PVar "iface") (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") (PVar "loc") (PVar "pub") (PVar "exact"))) (EIf (EBinOp "/=" (EVar "ns") (EVar "nsIface")) (EApp (EApp (EVar "declare") (EVar "ctx")) (ERecordUpdate (EVar "site") ((fa "dcKey" (EVar "key")) (fa "dcNs" (EVar "ns")) (fa "dcName" (EVar "name")) (fa "dcOwner" (EIf (EApp (EVar "isMember") (EVar "ns")) (EFieldAccess (EVar "site") "dcOwner") (EVar "None"))) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "exact")) (fa "dcPublic" (EVar "pub")) (fa "dcForm" (EIf (EBinOp "&&" (EVar "iface") (EBinOp "==" (EVar "ns") (EVar "nsTy"))) (EVar "FormInterface") (EVar "FormPlain")))))) (ELit LUnit)))
(DTypeSig false "declare" (TyFun (TyCon "Ctx") (TyFun (TyCon "Declared") (TyCon "Unit"))))
(DFunDef false "declare" ((PVar "ctx") (PVar "row")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "declared")) (EBinOp "::" (EVar "row") (EUnOp "!" (EFieldAccess (EVar "ctx") "declared")))))))
(DTypeSig false "isMember" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isMember" ((PVar "ns")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "ns") (EVar "nsCtor")) (EBinOp "==" (EVar "ns") (EVar "nsField"))) (EBinOp "==" (EVar "ns") (EVar "nsMethod"))))
(DTypeSig false "declOwner" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declOwner" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DData" ((rf "dataName" None)) true) () (EApp (EVar "Some") (EVar "dataName"))) (arm (PRec "DNewtype" ((rf "newtypeName" None)) true) () (EApp (EVar "Some") (EVar "newtypeName"))) (arm (PRec "DInterface" ((rf "name" None) (rf "methods" PWild)) true) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "valuePub" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "valuePub" (PWild PWild (PCon "True") PWild) (EVar "True"))
(DFunDef false "valuePub" ((PVar "ctx") (PVar "expSet") (PCon "False") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "expSet")) (EVar "n"))))
(DTypeSig false "collectExportedValues" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "collectExportedValues" ((PVar "ctx") (PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "collectExpValGo") (EVar "ctx")) (EVar "s")) (EVar "decls"))) (DoExpr (EVar "s"))))
(DTypeSig true "collectPreludeValues" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "collectPreludeValues" ((PVar "ctx") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "collectExportedValues") (EVar "ctx")) (EVar "decls"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EApp (EApp (EVar "each") (EApp (EApp (EVar "noteExtern") (EVar "ctx")) (EVar "s"))) (EVar "decls")) (ELit LUnit))) (DoExpr (EVar "s"))))
(DTypeSig false "noteExtern" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "noteExtern" ((PVar "ctx") (PVar "s") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" None)) true)) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "edName")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig false "collectExpValGo" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "collectExpValGo" ((PVar "ctx") (PVar "s") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DTypeSig" (PCon "True") (PVar "n") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DFunDef" (PCon "True") (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PCon "True")) (rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DLetGroup" (PCon "True") (PVar "binds")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "collectLetNames") (EVar "ctx")) (EVar "s")) (EVar "binds"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "inner") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "collectLetNames" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit")))))
(DFunDef false "collectLetNames" ((PVar "ctx") (PVar "s") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "defsOfDecl" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyFun (TyCon "DeclPos") (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "defsOfDecl" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "arg40") (PVar "loc") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n"))) true))) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))) (clause ((PCon "DTypeSig" PWild PWild PWild PWild)) (EListLit)) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "letGroupDef") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub"))) (EVar "binds"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "variants"))) false)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EApp (EVar "dataIsPub") (EVar "vis"))) (EVar "True")))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeCtors") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "variants"))))) (DoExpr (EBinOp "::" (EVar "tyDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EApp (EVar "ctorsPub") (EVar "vis"))) (EVar "variants")) (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p"))))))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True")))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeCtors") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EListLit (EVar "con"))))) (DoLet false false (PVar "site") (EApp (EVar "childSite") (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p")))) (DoExpr (EListLit (EVar "tyDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "False")) (EVar "nsCtor")) (EVar "con")) (EVar "site")))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "n"))) false)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True"))))) (clause ((PCon "DEffect" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsEffect")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsEffect")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True"))))) (clause ((PRec "DInterface" ((rf "pub" None) (rf "name" None) (rf "methods" None)) true)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (EVar "loc")) (EVar "pub")) (EVar "True")))) (DoLet false false (PVar "ifaceDef") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsIface")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EVar "loc")) (EVar "pub")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "InterfaceMethods") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "ifName") (EVar "m")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m")))))) (EVar "methods"))))) (DoExpr (EBinOp "::" (EVar "tyDef") (EBinOp "::" (EVar "ifaceDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "methods")) (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p")))))))) (clause ((PRec "DImpl" () true)) (EListLit)) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "arg40"))))
(DTypeSig false "letGroupDef" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "LetBind") (TyCon "DefEntry")))))))))
(DFunDef false "letGroupDef" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "fallback") (PVar "pub") (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "n") (PVar "loc")) (EApp (EApp (EVar "letBindSite") (EVar "fallback")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "loc"))) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))))
(DTypeSig false "variantDefs" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "variantDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PVar "variants") (PVar "locs0")) (ELetGroup ((lgb "def" (clause ((PVar "ns") (PVar "name") (PVar "site")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ns")) (EVar "name")) (EVar "site")))) (lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") (PCon "True"))) (PVar "rest")) (PVar "locs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "length") (EVar "fields"))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EVar "RecordCtor") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EVar "None")) (EBinOp "++" (EApp (EApp (EVar "zipFields") (EVar "fields")) (EApp (EApp (EVar "take") (EVar "n")) (EVar "locs"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "locs")))))))) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") (PCon "False"))) (PVar "rest")) (PVar "locs")) (EBlock (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EVar "RecordCtor") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EApp (EVar "childSite") (EVar "locs"))) (EBinOp "++" (EApp (EApp (EVar "zipFields") (EVar "fields")) (EListLit)) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "locs")))))))) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConPos" PWild)) (PVar "rest")) (PVar "locs")) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EApp (EVar "childSite") (EVar "locs"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "locs")))))) (lgb "zipFields" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "Field" (PVar "f") PWild) (PVar "fs")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsField")) (EVar "f")) (EVar "None")) (EApp (EApp (EVar "zipFields") (EVar "fs")) (EListLit)))) (clause ((PCons (PCon "Field" (PVar "f") PWild) (PVar "fs")) (PCons (PVar "l") (PVar "ls"))) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsField")) (EVar "f")) (EVar "l")) (EApp (EApp (EVar "zipFields") (EVar "fs")) (EVar "ls")))))) (EApp (EApp (EVar "go") (EVar "variants")) (EVar "locs0"))))
(DTypeSig false "childSite" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "childSite" ((PCons (PVar "l") PWild)) (EVar "l"))
(DFunDef false "childSite" ((PList)) (EVar "None"))
(DTypeSig false "memberDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "DefEntry"))))))))))
(DFunDef false "memberDef" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PVar "ns") (PVar "name") (PVar "site")) (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "ns")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "site"))) (EVar "pub")) (EApp (EVar "isSome") (EVar "site")))))
(DTypeSig false "methodDefs" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "methodDefs" (PWild PWild PWild PWild PWild (PList) PWild) (EListLit))
(DFunDef false "methodDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PCons (PVar "m") (PVar "ms")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ms")) (EListLit))))
(DFunDef false "methodDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PCons (PVar "m") (PVar "ms")) (PCons (PVar "c") (PVar "cs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))) (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ms")) (EVar "cs"))))
(DTypeSig false "emitDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "DefEntry") (TyCon "DefEntry")))))
(DFunDef false "emitDef" ((PVar "ctx") (PVar "uri") (PAs "d" (PCon "DefEntry" PWild PWild (PVar "key") (PVar "loc") PWild (PVar "exact")))) (EBlock (DoExpr (EIf (EVar "exact") (EApp (EApp (EApp (EApp (EVar "recordDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")))) (DoExpr (EVar "d"))))
(DTypeSig true "dataIsPub" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "dataIsPub" ((PCon "VisPrivate")) (EVar "False"))
(DFunDef false "dataIsPub" (PWild) (EVar "True"))
(DTypeSig false "ctorsPub" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "ctorsPub" ((PCon "VisPublic")) (EVar "True"))
(DFunDef false "ctorsPub" (PWild) (EVar "False"))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "variantName" false) (mem "Loc" false) (mem "LetBind" true) (mem "IfaceMethod" false) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "declPosLine" false) (mem "declPosEndLine" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "ScopeWrite" true) (mem "scope" false) (mem "bump" false) (mem "hmGetC" false) (mem "hmSetC" false))))
(DUse false (UseGroup ("tools" "refindex_data") ((mem "DeclForm" true) (mem "Declared" true))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsVal" false) (mem "nsTy" false) (mem "nsCtor" false) (mem "nsField" false) (mem "nsMethod" false) (mem "nsIface" false) (mem "nsEffect" false) (mem "mkKey" false))))
(DUse false (UseGroup ("tools" "refindex_record") ((mem "recordDef" false) (mem "pushDef" false))))
(DUse false (UseGroup ("tools" "refindex_sites") ((mem "withUri" false) (mem "letBindSite" false) (mem "ifName" false) (mem "bareDecl" false) (mem "isInterface" false) (mem "nameLocOf" false) (mem "childLocsOf" false) (mem "childLocOr" false))))
(DData Public "DefEntry" () ((variant "DefEntry" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Loc") (TyCon "Bool") (TyCon "Bool")))) ())
(DTypeSig true "collectDefs" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "DeclPos"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))
(DFunDef false "collectDefs" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "d") (PVar "p")) (PVar "rest"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EVar "nameLocOf") (EVar "uri")) (EVar "p"))) (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "defsOfDecl") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "d")) (EVar "loc")) (EVar "p"))) (DoLet false false (PVar "site") (ERecordCreate "Declared" ((fa "dcKey" (ELit (LString ""))) (fa "dcNs" (EVar "nsVal")) (fa "dcName" (ELit (LString ""))) (fa "dcModule" (EVar "mid")) (fa "dcOwner" (EApp (EVar "declOwner") (EVar "d"))) (fa "dcUri" (EVar "uri")) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "True")) (fa "dcPublic" (EVar "False")) (fa "dcForm" (EVar "FormSignature")) (fa "dcFirst" (EApp (EVar "declPosLine") (EVar "p"))) (fa "dcLast" (EApp (EVar "declPosEndLine") (EVar "p")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "declareSignature") (EVar "ctx")) (EVar "expSet")) (EVar "site")) (EVar "d"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "declareEntry") (EVar "ctx")) (EVar "site")) (EApp (EVar "isInterface") (EVar "d")))) (EVar "entries"))) (DoExpr (EBinOp "++" (EVar "entries") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "declareSignature" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Declared") (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "declareSignature" ((PVar "ctx") (PVar "expSet") (PVar "site") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DTypeSig" (PVar "pub") (PVar "n") PWild PWild) () (EApp (EApp (EVar "declare") (EVar "ctx")) (ERecordUpdate (EVar "site") ((fa "dcKey" (EApp (EApp (EApp (EVar "mkKey") (EFieldAccess (EVar "site") "dcModule")) (EVar "nsVal")) (EVar "n"))) (fa "dcName" (EVar "n")) (fa "dcPublic" (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "declareEntry" (TyFun (TyCon "Ctx") (TyFun (TyCon "Declared") (TyFun (TyCon "Bool") (TyFun (TyCon "DefEntry") (TyCon "Unit"))))))
(DFunDef false "declareEntry" ((PVar "ctx") (PVar "site") (PVar "iface") (PCon "DefEntry" (PVar "ns") (PVar "name") (PVar "key") (PVar "loc") (PVar "pub") (PVar "exact"))) (EIf (EBinOp "/=" (EVar "ns") (EVar "nsIface")) (EApp (EApp (EVar "declare") (EVar "ctx")) (ERecordUpdate (EVar "site") ((fa "dcKey" (EVar "key")) (fa "dcNs" (EVar "ns")) (fa "dcName" (EVar "name")) (fa "dcOwner" (EIf (EApp (EVar "isMember") (EVar "ns")) (EFieldAccess (EVar "site") "dcOwner") (EVar "None"))) (fa "dcLoc" (EVar "loc")) (fa "dcExact" (EVar "exact")) (fa "dcPublic" (EVar "pub")) (fa "dcForm" (EIf (EBinOp "&&" (EVar "iface") (EBinOp "==" (EVar "ns") (EVar "nsTy"))) (EVar "FormInterface") (EVar "FormPlain")))))) (ELit LUnit)))
(DTypeSig false "declare" (TyFun (TyCon "Ctx") (TyFun (TyCon "Declared") (TyCon "Unit"))))
(DFunDef false "declare" ((PVar "ctx") (PVar "row")) (EBlock (DoExpr (EApp (EVar "bump") (EVar "ctx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "declared")) (EBinOp "::" (EVar "row") (EUnOp "!" (EFieldAccess (EVar "ctx") "declared")))))))
(DTypeSig false "isMember" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isMember" ((PVar "ns")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "ns") (EVar "nsCtor")) (EBinOp "==" (EVar "ns") (EVar "nsField"))) (EBinOp "==" (EVar "ns") (EVar "nsMethod"))))
(DTypeSig false "declOwner" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declOwner" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PRec "DData" ((rf "dataName" None)) true) () (EApp (EVar "Some") (EVar "dataName"))) (arm (PRec "DNewtype" ((rf "newtypeName" None)) true) () (EApp (EVar "Some") (EVar "newtypeName"))) (arm (PRec "DInterface" ((rf "name" None) (rf "methods" PWild)) true) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "valuePub" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "valuePub" (PWild PWild (PCon "True") PWild) (EVar "True"))
(DFunDef false "valuePub" ((PVar "ctx") (PVar "expSet") (PCon "False") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "hmGetC") (EVar "ctx")) (EVar "expSet")) (EVar "n"))))
(DTypeSig false "collectExportedValues" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "collectExportedValues" ((PVar "ctx") (PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "collectExpValGo") (EVar "ctx")) (EVar "s")) (EVar "decls"))) (DoExpr (EVar "s"))))
(DTypeSig true "collectPreludeValues" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "collectPreludeValues" ((PVar "ctx") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "collectExportedValues") (EVar "ctx")) (EVar "decls"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "runtime"))) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "noteExtern") (EVar "ctx")) (EVar "s"))) (EVar "decls")) (ELit LUnit))) (DoExpr (EVar "s"))))
(DTypeSig false "noteExtern" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "noteExtern" ((PVar "ctx") (PVar "s") (PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" None)) true)) () (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "edName")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig false "collectExpValGo" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "collectExpValGo" ((PVar "ctx") (PVar "s") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DTypeSig" (PCon "True") (PVar "n") PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DFunDef" (PCon "True") (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PCon "True")) (rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DLetGroup" (PCon "True") (PVar "binds")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "collectLetNames") (EVar "ctx")) (EVar "s")) (EVar "binds"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "inner") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "collectLetNames" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Unit")))))
(DFunDef false "collectLetNames" ((PVar "ctx") (PVar "s") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EVar "ctx")) (EVar "s")) (EVar "n")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "defsOfDecl" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyFun (TyCon "Loc") (TyFun (TyCon "DeclPos") (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "defsOfDecl" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "arg40") (PVar "loc") (PVar "p")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PVar "pub")) (rf "edName" (PVar "n"))) true))) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))) (clause ((PCon "DTypeSig" PWild PWild PWild PWild)) (EListLit)) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "letGroupDef") (EVar "ctx")) (EVar "expSet")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub"))) (EVar "binds"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "variants"))) false)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EApp (EVar "dataIsPub") (EVar "vis"))) (EVar "True")))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeCtors") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "variants"))))) (DoExpr (EBinOp "::" (EVar "tyDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "variantDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EApp (EVar "ctorsPub") (EVar "vis"))) (EVar "variants")) (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p"))))))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True")))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "TypeCtors") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EListLit (EVar "con"))))) (DoLet false false (PVar "site") (EApp (EVar "childSite") (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p")))) (DoExpr (EListLit (EVar "tyDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "False")) (EVar "nsCtor")) (EVar "con")) (EVar "site")))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasPub" (PVar "pub")) (rf "tyAliasName" (PVar "n"))) false)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True"))))) (clause ((PCon "DEffect" (PVar "pub") (PVar "n") PWild PWild PWild PWild)) (EListLit (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsEffect")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsEffect")) (EVar "n"))) (EVar "loc")) (EVar "pub")) (EVar "True"))))) (clause ((PRec "DInterface" ((rf "pub" None) (rf "name" None) (rf "methods" None)) true)) (EBlock (DoLet false false (PVar "tyDef") (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsTy")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsTy")) (EVar "name"))) (EVar "loc")) (EVar "pub")) (EVar "True")))) (DoLet false false (PVar "ifaceDef") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsIface")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EVar "loc")) (EVar "pub")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EApp (EVar "InterfaceMethods") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsIface")) (EVar "name"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "ifName") (EVar "m")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m")))))) (EVar "methods"))))) (DoExpr (EBinOp "::" (EVar "tyDef") (EBinOp "::" (EVar "ifaceDef") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "methods")) (EApp (EApp (EVar "childLocsOf") (EVar "uri")) (EVar "p")))))))) (clause ((PRec "DImpl" () true)) (EListLit)) (clause ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "arg40"))))
(DTypeSig false "letGroupDef" (TyFun (TyCon "Ctx") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "LetBind") (TyCon "DefEntry")))))))))
(DFunDef false "letGroupDef" ((PVar "ctx") (PVar "expSet") (PVar "mid") (PVar "uri") (PVar "fallback") (PVar "pub") (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "n") (PVar "loc")) (EApp (EApp (EVar "letBindSite") (EVar "fallback")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "nsVal")) (EVar "n")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsVal")) (EVar "n"))) (EApp (EApp (EVar "withUri") (EVar "uri")) (EVar "loc"))) (EApp (EApp (EApp (EApp (EVar "valuePub") (EVar "ctx")) (EVar "expSet")) (EVar "pub")) (EVar "n"))) (EVar "True"))))))
(DTypeSig false "variantDefs" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "variantDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PVar "variants") (PVar "locs0")) (ELetGroup ((lgb "def" (clause ((PVar "ns") (PVar "name") (PVar "site")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ns")) (EVar "name")) (EVar "site")))) (lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") (PCon "True"))) (PVar "rest")) (PVar "locs")) (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EVar "fields"))) (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EVar "RecordCtor") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EVar "None")) (EBinOp "++" (EApp (EApp (EVar "zipFields") (EVar "fields")) (EApp (EApp (EVar "take") (EVar "n")) (EVar "locs"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "locs")))))))) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") (PCon "False"))) (PVar "rest")) (PVar "locs")) (EBlock (DoExpr (EApp (EApp (EVar "scope") (EVar "ctx")) (EApp (EVar "RecordCtor") (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "nsCtor")) (EVar "cn"))))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EApp (EVar "childSite") (EVar "locs"))) (EBinOp "++" (EApp (EApp (EVar "zipFields") (EVar "fields")) (EListLit)) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "locs")))))))) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConPos" PWild)) (PVar "rest")) (PVar "locs")) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsCtor")) (EVar "cn")) (EApp (EVar "childSite") (EVar "locs"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "locs")))))) (lgb "zipFields" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PCon "Field" (PVar "f") PWild) (PVar "fs")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsField")) (EVar "f")) (EVar "None")) (EApp (EApp (EVar "zipFields") (EVar "fs")) (EListLit)))) (clause ((PCons (PCon "Field" (PVar "f") PWild) (PVar "fs")) (PCons (PVar "l") (PVar "ls"))) (EBinOp "::" (EApp (EApp (EApp (EVar "def") (EVar "nsField")) (EVar "f")) (EVar "l")) (EApp (EApp (EVar "zipFields") (EVar "fs")) (EVar "ls")))))) (EApp (EApp (EVar "go") (EVar "variants")) (EVar "locs0"))))
(DTypeSig false "childSite" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "childSite" ((PCons (PVar "l") PWild)) (EVar "l"))
(DFunDef false "childSite" ((PList)) (EVar "None"))
(DTypeSig false "memberDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "DefEntry"))))))))))
(DFunDef false "memberDef" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PVar "ns") (PVar "name") (PVar "site")) (EApp (EApp (EApp (EVar "emitDef") (EVar "ctx")) (EVar "uri")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DefEntry") (EVar "ns")) (EVar "name")) (EApp (EApp (EApp (EVar "mkKey") (EVar "mid")) (EVar "ns")) (EVar "name"))) (EApp (EApp (EVar "childLocOr") (EVar "loc")) (EVar "site"))) (EVar "pub")) (EApp (EVar "isSome") (EVar "site")))))
(DTypeSig false "methodDefs" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DefEntry"))))))))))
(DFunDef false "methodDefs" (PWild PWild PWild PWild PWild (PList) PWild) (EListLit))
(DFunDef false "methodDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PCons (PVar "m") (PVar "ms")) (PList)) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ms")) (EListLit))))
(DFunDef false "methodDefs" ((PVar "ctx") (PVar "mid") (PVar "uri") (PVar "loc") (PVar "pub") (PCons (PVar "m") (PVar "ms")) (PCons (PVar "c") (PVar "cs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberDef") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "nsMethod")) (EApp (EVar "ifName") (EVar "m"))) (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodDefs") (EVar "ctx")) (EVar "mid")) (EVar "uri")) (EVar "loc")) (EVar "pub")) (EVar "ms")) (EVar "cs"))))
(DTypeSig false "emitDef" (TyFun (TyCon "Ctx") (TyFun (TyCon "String") (TyFun (TyCon "DefEntry") (TyCon "DefEntry")))))
(DFunDef false "emitDef" ((PVar "ctx") (PVar "uri") (PAs "d" (PCon "DefEntry" PWild PWild (PVar "key") (PVar "loc") PWild (PVar "exact")))) (EBlock (DoExpr (EIf (EVar "exact") (EApp (EApp (EApp (EApp (EVar "recordDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "pushDef") (EVar "ctx")) (EVar "key")) (EVar "uri")) (EVar "loc")))) (DoExpr (EVar "d"))))
(DTypeSig true "dataIsPub" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "dataIsPub" ((PCon "VisPrivate")) (EVar "False"))
(DFunDef false "dataIsPub" (PWild) (EVar "True"))
(DTypeSig false "ctorsPub" (TyFun (TyCon "DataVis") (TyCon "Bool")))
(DFunDef false "ctorsPub" ((PCon "VisPublic")) (EVar "True"))
(DFunDef false "ctorsPub" (PWild) (EVar "False"))
