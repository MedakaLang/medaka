# META
source_lines=158
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/refindex_imports.mdk — the names a module's imports bring in scope, an
-- explicit one before a wildcard's.

import frontend.ast.{
  UseMember(..), UsePath(..), useMemberOrigin, useMemberLocal, Decl(..)
}
import frontend.import_qualifier.{qualifierAliases}
import frontend.visibility.{
  explicitOverWild, importPathOf, useModId, viewFor, ExportView(..)
}
import hash_map.{HashMap}
import support.util.{splitLast}
import tools.refindex_context.{
  Ctx, NameRow(..), membersIn, labelsIn, methodsIn, hmGetC, hmSetC, originFor,
  importRowKey
}
import tools.refindex_exports.{addPrivate, surfaceRows, typeCtorRows}
import tools.refindex_keys.{
  nsMethod, nsIface, nsEffect, scopeSlot, namespaces, plainNamespaces, joinDotL
}

-- Where one module's imports land.  [impEnv] is the module's scope, [impAlias] the modules
-- each of its qualifiers names, and [impClash] the further keys two imports of one rung
-- bind a slot to.  [impTrack] says the module is a test subject, whose imported names are
-- kept for its sibling too (`addPrivate`).
public export data ImportScope = ImportScope {
  impCtx : Ctx,
  impMe : String,
  impEnv : HashMap String String,
  impAlias : HashMap String (List String),
  impClash : HashMap String (List String),
  impTrack : Bool,
}

-- One import's rows, each under its local name, bound in source order under
-- `explicitOverWild`: a wildcard's row for a name an explicit import binds in that
-- namespace is left out, so the explicit binding is the one `impEnv` keeps.
export
processImports : ImportScope -> List Decl -> List Decl -> Unit
processImports sc decls examples =
  bindImportRows
    sc
    (explicitOverWild importRowKey (_ => True) (importRows sc) decls)
  bindImportRows sc (unboundRows sc (flatMap (importLabelRows sc) decls))
  importAliases sc decls
  importAliases sc (qualifierAliases (decls ++ examples) decls)

bindImportRows : ImportScope -> List NameRow -> Unit
bindImportRows sc rows =
  each ((NameRow ns l originKey) => bindImported sc ns l originKey) rows

-- Any import of a module brings every effect label it exports, bare
-- (docs/spec/SYNTAX.md's import table), behind a label an import names.
importLabelRows : ImportScope -> Decl -> List NameRow
importLabelRows sc d = match importPathOf d
  Some path if useModId path /= "core" =>
    map
      ((name, key) => NameRow nsEffect name key)
      (labelsIn sc.impCtx (useModId path))
  _ => []

unboundRows : ImportScope -> List NameRow -> List NameRow
unboundRows sc rows =
  filter (row => isNone (hmGetC sc.impCtx sc.impEnv (importRowKey row))) rows

importAliases : ImportScope -> List Decl -> Unit
importAliases _ [] = ()
importAliases sc ((DUse _ (UseAlias srcPath alias) _) :: rest) =
  hmSetC
    sc.impCtx
    sc.impAlias
    alias
    (joinDotL srcPath :: optionOr [] (hmGetC sc.impCtx sc.impAlias alias))
  importAliases sc rest
importAliases sc ((DAttrib _ inner) :: rest) = importAliases sc (inner :: rest)
importAliases sc (_ :: rest) = importAliases sc rest

importRows : ImportScope -> Decl -> List NameRow
importRows sc d = match importPathOf d
  Some path => importPathRows sc path
  None => []

importPathRows : ImportScope -> UsePath -> List NameRow
importPathRows sc (UseName ns) = match splitLast ns
  Some (pre, nm) => importPlainRows sc (joinDotL pre) nm nm
  None => []
importPathRows sc (UseGroup srcPath members) =
  flatMap (importMemberRows sc (joinDotL srcPath)) members
importPathRows sc (UseWild srcPath) = importWildRows sc (joinDotL srcPath)
importPathRows _ (UseAlias _ _) = []

-- `import m.{T(..)}`: the constructors of `T` that `srcMod` exports enter scope
-- under their own names, after the member itself; a plain member binds none
-- (`importPlainRows`).
importMemberRows : ImportScope -> String -> UseMember -> List NameRow
importMemberRows sc srcMod m =
  let o = useMemberOrigin m
  let (own, ctors) = match m
    UseMember _ True _ _ => (
      importOneRows sc srcMod o (useMemberLocal m),
      typeCtorRows sc.impCtx sc.impMe srcMod o,
    )
    _ => (importPlainRows sc srcMod o (useMemberLocal m), [])
  own ++ ctors

importOneRows : ImportScope -> String -> String -> String -> List NameRow
importOneRows sc srcMod o l = flatMap (importNsRows sc srcMod o l) namespaces

-- The rows of a plain member or a dotted name: `importOneRows` without a
-- constructor row, since such an import binds no constructor
-- (docs/spec/SYNTAX.md's import table).
importPlainRows : ImportScope -> String -> String -> String -> List NameRow
importPlainRows sc srcMod o l =
  flatMap (importNsRows sc srcMod o l) plainNamespaces

importNsRows : ImportScope ->
  String ->
  String ->
  String ->
  String ->
  List NameRow
importNsRows sc srcMod o l ns = match originFor sc.impCtx sc.impMe srcMod ns o
  Some originKey => [NameRow ns l originKey]
  None => []

-- Bind [name] of namespace [ns] to [originKey].  The module's own names come after every
-- import, so a slot another key already has is two imports of one rung.
bindImported : ImportScope -> String -> String -> String -> Unit
bindImported sc ns l originKey =
  let slot = scopeSlot ns l
  match hmGetC sc.impCtx sc.impEnv slot
    Some prior if prior /= originKey =>
      hmSetC
        sc.impCtx
        sc.impClash
        slot
        (prior :: optionOr [] (hmGetC sc.impCtx sc.impClash slot))
    _ => ()
  hmSetC sc.impCtx sc.impEnv slot originKey
  if sc.impTrack then
    addPrivate sc.impCtx sc.impMe ns l originKey
    if ns == nsIface then trackMethods sc originKey

-- A subject's sibling reads the methods of an interface the subject imports, though the
-- import binds none of them.
trackMethods : ImportScope -> String -> Unit
trackMethods sc ifaceKey =
  each
    ((name, key) => addPrivate sc.impCtx sc.impMe nsMethod name key)
    (methodsIn sc.impCtx ifaceKey)

importWildRows : ImportScope -> String -> List NameRow
importWildRows sc srcMod =
  let exported = membersIn sc.impCtx False srcMod
  let private = match viewFor sc.impCtx.sibs sc.impMe srcMod
    FullView => membersIn sc.impCtx True srcMod
    ExportedView => []
  surfaceRows sc.impCtx srcMod exported private
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "UseMember" true) (mem "UsePath" true) (mem "useMemberOrigin" false) (mem "useMemberLocal" false) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "qualifierAliases" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "explicitOverWild" false) (mem "importPathOf" false) (mem "useModId" false) (mem "viewFor" false) (mem "ExportView" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitLast" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "NameRow" true) (mem "membersIn" false) (mem "labelsIn" false) (mem "methodsIn" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "originFor" false) (mem "importRowKey" false))))
(DUse false (UseGroup ("tools" "refindex_exports") ((mem "addPrivate" false) (mem "surfaceRows" false) (mem "typeCtorRows" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsMethod" false) (mem "nsIface" false) (mem "nsEffect" false) (mem "scopeSlot" false) (mem "namespaces" false) (mem "plainNamespaces" false) (mem "joinDotL" false))))
(DData Public "ImportScope" () ((variant "ImportScope" (ConNamed (field "impCtx" (TyCon "Ctx")) (field "impMe" (TyCon "String")) (field "impEnv" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "impAlias" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "impClash" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "impTrack" (TyCon "Bool"))))) ())
(DTypeSig true "processImports" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "processImports" ((PVar "sc") (PVar "decls") (PVar "examples")) (EBlock (DoExpr (EApp (EApp (EVar "bindImportRows") (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "importRowKey")) (ELam (PWild) (EVar "True"))) (EApp (EVar "importRows") (EVar "sc"))) (EVar "decls")))) (DoExpr (EApp (EApp (EVar "bindImportRows") (EVar "sc")) (EApp (EApp (EVar "unboundRows") (EVar "sc")) (EApp (EApp (EVar "flatMap") (EApp (EVar "importLabelRows") (EVar "sc"))) (EVar "decls"))))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EApp (EApp (EVar "qualifierAliases") (EBinOp "++" (EVar "decls") (EVar "examples"))) (EVar "decls"))))))
(DTypeSig false "bindImportRows" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyCon "Unit"))))
(DFunDef false "bindImportRows" ((PVar "sc") (PVar "rows")) (EApp (EApp (EVar "each") (ELam ((PCon "NameRow" (PVar "ns") (PVar "l") (PVar "originKey"))) (EApp (EApp (EApp (EApp (EVar "bindImported") (EVar "sc")) (EVar "ns")) (EVar "l")) (EVar "originKey")))) (EVar "rows")))
(DTypeSig false "importLabelRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "importLabelRows" ((PVar "sc") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) ((GBool (EBinOp "/=" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EVar "NameRow") (EVar "nsEffect")) (EVar "name")) (EVar "key")))) (EApp (EApp (EVar "labelsIn") (EFieldAccess (EVar "sc") "impCtx")) (EApp (EVar "useModId") (EVar "path"))))) (arm PWild () (EListLit))))
(DTypeSig false "unboundRows" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "unboundRows" ((PVar "sc") (PVar "rows")) (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EApp (EVar "importRowKey") (EVar "row")))))) (EVar "rows")))
(DTypeSig false "importAliases" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "importAliases" (PWild (PList)) (ELit LUnit))
(DFunDef false "importAliases" ((PVar "sc") (PCons (PCon "DUse" PWild (PCon "UseAlias" (PVar "srcPath") (PVar "alias")) PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impAlias")) (EVar "alias")) (EBinOp "::" (EApp (EVar "joinDotL") (EVar "srcPath")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impAlias")) (EVar "alias")))))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "rest")))))
(DFunDef false "importAliases" ((PVar "sc") (PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EApp (EVar "importAliases") (EVar "sc")) (EBinOp "::" (EVar "inner") (EVar "rest"))))
(DFunDef false "importAliases" ((PVar "sc") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "rest")))
(DTypeSig false "importRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "importRows" ((PVar "sc") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "importPathRows") (EVar "sc")) (EVar "path"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "importPathRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLast") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "importPlainRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EVar "nm"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "importMemberRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseWild" (PVar "srcPath"))) (EApp (EApp (EVar "importWildRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "srcPath"))))
(DFunDef false "importPathRows" (PWild (PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "importMemberRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "importMemberRows" ((PVar "sc") (PVar "srcMod") (PVar "m")) (EBlock (DoLet false false (PVar "o") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoLet false false (PTuple (PVar "own") (PVar "ctors")) (EMatch (EVar "m") (arm (PCon "UseMember" PWild (PCon "True") PWild PWild) () (ETuple (EApp (EApp (EApp (EApp (EVar "importOneRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EApp (EApp (EApp (EApp (EVar "typeCtorRows") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (EVar "o")))) (arm PWild () (ETuple (EApp (EApp (EApp (EApp (EVar "importPlainRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EListLit))))) (DoExpr (EBinOp "++" (EVar "own") (EVar "ctors")))))
(DTypeSig false "importOneRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "importOneRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "importNsRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EVar "l"))) (EVar "namespaces")))
(DTypeSig false "importPlainRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "importPlainRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "importNsRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EVar "l"))) (EVar "plainNamespaces")))
(DTypeSig false "importNsRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow"))))))))
(DFunDef false "importNsRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l") (PVar "ns")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (EVar "ns")) (EVar "o")) (arm (PCon "Some" (PVar "originKey")) () (EListLit (EApp (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "l")) (EVar "originKey")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "bindImported" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "bindImported" ((PVar "sc") (PVar "ns") (PVar "l") (PVar "originKey")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "l"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EVar "slot")) (arm (PCon "Some" (PVar "prior")) ((GBool (EBinOp "/=" (EVar "prior") (EVar "originKey")))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impClash")) (EVar "slot")) (EBinOp "::" (EVar "prior") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impClash")) (EVar "slot")))))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EVar "slot")) (EVar "originKey"))) (DoExpr (EIf (EFieldAccess (EVar "sc") "impTrack") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "ns")) (EVar "l")) (EVar "originKey"))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsIface")) (EApp (EApp (EVar "trackMethods") (EVar "sc")) (EVar "originKey")) (ELit LUnit)))) (ELit LUnit)))))
(DTypeSig false "trackMethods" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "trackMethods" ((PVar "sc") (PVar "ifaceKey")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "nsMethod")) (EVar "name")) (EVar "key")))) (EApp (EApp (EVar "methodsIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "ifaceKey"))))
(DTypeSig false "importWildRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "importWildRows" ((PVar "sc") (PVar "srcMod")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EApp (EVar "membersIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "False")) (EVar "srcMod"))) (DoLet false false (PVar "private") (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EFieldAccess (EVar "sc") "impCtx") "sibs")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (arm (PCon "FullView") () (EApp (EApp (EApp (EVar "membersIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "True")) (EVar "srcMod"))) (arm (PCon "ExportedView") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "surfaceRows") (EFieldAccess (EVar "sc") "impCtx")) (EVar "srcMod")) (EVar "exported")) (EVar "private")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "UseMember" true) (mem "UsePath" true) (mem "useMemberOrigin" false) (mem "useMemberLocal" false) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "qualifierAliases" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "explicitOverWild" false) (mem "importPathOf" false) (mem "useModId" false) (mem "viewFor" false) (mem "ExportView" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "splitLast" false))))
(DUse false (UseGroup ("tools" "refindex_context") ((mem "Ctx" false) (mem "NameRow" true) (mem "membersIn" false) (mem "labelsIn" false) (mem "methodsIn" false) (mem "hmGetC" false) (mem "hmSetC" false) (mem "originFor" false) (mem "importRowKey" false))))
(DUse false (UseGroup ("tools" "refindex_exports") ((mem "addPrivate" false) (mem "surfaceRows" false) (mem "typeCtorRows" false))))
(DUse false (UseGroup ("tools" "refindex_keys") ((mem "nsMethod" false) (mem "nsIface" false) (mem "nsEffect" false) (mem "scopeSlot" false) (mem "namespaces" false) (mem "plainNamespaces" false) (mem "joinDotL" false))))
(DData Public "ImportScope" () ((variant "ImportScope" (ConNamed (field "impCtx" (TyCon "Ctx")) (field "impMe" (TyCon "String")) (field "impEnv" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String"))) (field "impAlias" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "impClash" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))) (field "impTrack" (TyCon "Bool"))))) ())
(DTypeSig true "processImports" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "processImports" ((PVar "sc") (PVar "decls") (PVar "examples")) (EBlock (DoExpr (EApp (EApp (EVar "bindImportRows") (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "importRowKey")) (ELam (PWild) (EVar "True"))) (EApp (EVar "importRows") (EVar "sc"))) (EVar "decls")))) (DoExpr (EApp (EApp (EVar "bindImportRows") (EVar "sc")) (EApp (EApp (EVar "unboundRows") (EVar "sc")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "importLabelRows") (EVar "sc"))) (EVar "decls"))))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EApp (EApp (EVar "qualifierAliases") (EBinOp "++" (EVar "decls") (EVar "examples"))) (EVar "decls"))))))
(DTypeSig false "bindImportRows" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyCon "Unit"))))
(DFunDef false "bindImportRows" ((PVar "sc") (PVar "rows")) (EApp (EApp (EDictApp "each") (ELam ((PCon "NameRow" (PVar "ns") (PVar "l") (PVar "originKey"))) (EApp (EApp (EApp (EApp (EVar "bindImported") (EVar "sc")) (EVar "ns")) (EVar "l")) (EVar "originKey")))) (EVar "rows")))
(DTypeSig false "importLabelRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "importLabelRows" ((PVar "sc") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) ((GBool (EBinOp "/=" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EVar "NameRow") (EVar "nsEffect")) (EVar "name")) (EVar "key")))) (EApp (EApp (EVar "labelsIn") (EFieldAccess (EVar "sc") "impCtx")) (EApp (EVar "useModId") (EVar "path"))))) (arm PWild () (EListLit))))
(DTypeSig false "unboundRows" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "NameRow")) (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "unboundRows" ((PVar "sc") (PVar "rows")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EApp (EVar "importRowKey") (EVar "row")))))) (EVar "rows")))
(DTypeSig false "importAliases" (TyFun (TyCon "ImportScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "importAliases" (PWild (PList)) (ELit LUnit))
(DFunDef false "importAliases" ((PVar "sc") (PCons (PCon "DUse" PWild (PCon "UseAlias" (PVar "srcPath") (PVar "alias")) PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impAlias")) (EVar "alias")) (EBinOp "::" (EApp (EVar "joinDotL") (EVar "srcPath")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impAlias")) (EVar "alias")))))) (DoExpr (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "rest")))))
(DFunDef false "importAliases" ((PVar "sc") (PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EApp (EVar "importAliases") (EVar "sc")) (EBinOp "::" (EVar "inner") (EVar "rest"))))
(DFunDef false "importAliases" ((PVar "sc") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "importAliases") (EVar "sc")) (EVar "rest")))
(DTypeSig false "importRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "importRows" ((PVar "sc") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "importPathRows") (EVar "sc")) (EVar "path"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "importPathRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "splitLast") (EVar "ns")) (arm (PCon "Some" (PTuple (PVar "pre") (PVar "nm"))) () (EApp (EApp (EApp (EApp (EVar "importPlainRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "pre"))) (EVar "nm")) (EVar "nm"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseGroup" (PVar "srcPath") (PVar "members"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "importMemberRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "srcPath")))) (EVar "members")))
(DFunDef false "importPathRows" ((PVar "sc") (PCon "UseWild" (PVar "srcPath"))) (EApp (EApp (EVar "importWildRows") (EVar "sc")) (EApp (EVar "joinDotL") (EVar "srcPath"))))
(DFunDef false "importPathRows" (PWild (PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "importMemberRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "NameRow"))))))
(DFunDef false "importMemberRows" ((PVar "sc") (PVar "srcMod") (PVar "m")) (EBlock (DoLet false false (PVar "o") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoLet false false (PTuple (PVar "own") (PVar "ctors")) (EMatch (EVar "m") (arm (PCon "UseMember" PWild (PCon "True") PWild PWild) () (ETuple (EApp (EApp (EApp (EApp (EVar "importOneRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EApp (EApp (EApp (EApp (EVar "typeCtorRows") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (EVar "o")))) (arm PWild () (ETuple (EApp (EApp (EApp (EApp (EVar "importPlainRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EApp (EVar "useMemberLocal") (EVar "m"))) (EListLit))))) (DoExpr (EBinOp "++" (EVar "own") (EVar "ctors")))))
(DTypeSig false "importOneRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "importOneRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "importNsRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EVar "l"))) (EVar "namespaces")))
(DTypeSig false "importPlainRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))))
(DFunDef false "importPlainRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "importNsRows") (EVar "sc")) (EVar "srcMod")) (EVar "o")) (EVar "l"))) (EVar "plainNamespaces")))
(DTypeSig false "importNsRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow"))))))))
(DFunDef false "importNsRows" ((PVar "sc") (PVar "srcMod") (PVar "o") (PVar "l") (PVar "ns")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "originFor") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (EVar "ns")) (EVar "o")) (arm (PCon "Some" (PVar "originKey")) () (EListLit (EApp (EApp (EApp (EVar "NameRow") (EVar "ns")) (EVar "l")) (EVar "originKey")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "bindImported" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "bindImported" ((PVar "sc") (PVar "ns") (PVar "l") (PVar "originKey")) (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "scopeSlot") (EVar "ns")) (EVar "l"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EVar "slot")) (arm (PCon "Some" (PVar "prior")) ((GBool (EBinOp "/=" (EVar "prior") (EVar "originKey")))) (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impClash")) (EVar "slot")) (EBinOp "::" (EVar "prior") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EVar "hmGetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impClash")) (EVar "slot")))))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hmSetC") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impEnv")) (EVar "slot")) (EVar "originKey"))) (DoExpr (EIf (EFieldAccess (EVar "sc") "impTrack") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "ns")) (EVar "l")) (EVar "originKey"))) (DoExpr (EIf (EBinOp "==" (EVar "ns") (EVar "nsIface")) (EApp (EApp (EVar "trackMethods") (EVar "sc")) (EVar "originKey")) (ELit LUnit)))) (ELit LUnit)))))
(DTypeSig false "trackMethods" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "trackMethods" ((PVar "sc") (PVar "ifaceKey")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "name") (PVar "key"))) (EApp (EApp (EApp (EApp (EApp (EVar "addPrivate") (EFieldAccess (EVar "sc") "impCtx")) (EFieldAccess (EVar "sc") "impMe")) (EVar "nsMethod")) (EVar "name")) (EVar "key")))) (EApp (EApp (EVar "methodsIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "ifaceKey"))))
(DTypeSig false "importWildRows" (TyFun (TyCon "ImportScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameRow")))))
(DFunDef false "importWildRows" ((PVar "sc") (PVar "srcMod")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EApp (EVar "membersIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "False")) (EVar "srcMod"))) (DoLet false false (PVar "private") (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EFieldAccess (EVar "sc") "impCtx") "sibs")) (EFieldAccess (EVar "sc") "impMe")) (EVar "srcMod")) (arm (PCon "FullView") () (EApp (EApp (EApp (EVar "membersIn") (EFieldAccess (EVar "sc") "impCtx")) (EVar "True")) (EVar "srcMod"))) (arm (PCon "ExportedView") () (EListLit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "surfaceRows") (EFieldAccess (EVar "sc") "impCtx")) (EVar "srcMod")) (EVar "exported")) (EVar "private")))))
