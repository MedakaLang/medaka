# META
source_lines=203
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_env.mdk - the names a module's checks look up: `Env`,
-- the module's top-level names over the prelude's, and `Scope`, the locals of the
-- expression being walked.  `frontend/resolve.mdk` builds an `Env`; the checks
-- only read it.

import frontend.ast.{Ident(..), identModule}
import hash_map as HM
import support.name_index.{NameIndex, NameSet, nsHas, nsSize, nsNames}
import support.ordmap.{OrdMap, omEmpty, omInsert, omHasKey, omFromNames, omKeys}
import support.opcount.{opBump}
import frontend.typo_index.{TypoIndex}
import support.util.{reverseL}
import frontend.visibility.{ModuleExports(..)}
import frontend.name_scope.{NameBinding(..), NameScope, occurrenceBinding}
import frontend.resolve_trust.{TrustClass}

-- ── the names of a module ─────────────────────────────────────────────────
-- A field that is asked "does it hold this name?" at every occurrence is a hash set
-- (`NameSet`), built once per `Env`; the lists are only walked.
--
-- `values`, `types` and `ctors` are the module's own layer over the prelude's, which
-- every module shares: read them through `hasValue`, `hasType` and `hasCtor`.
public export data Env = Env {
  values : NameSet,
  types : NameSet,
  ctors : NameSet,
  preludeValues : NameSet,
  preludeTypes : NameSet,
  preludeCtors : NameSet,
  -- field name -> its owners in registration order, each the declaring constructor's
  -- name and module (`""` for this module)
  fieldOwnersIdx : HM.HashMap String (List (String, String)),
  interfaces : OrdMap Unit,
  -- (interface, methods)
  ifaceMethods : List (String, List String),
  effects : List String,
  imported : NameSet,
  -- (module, its exported values) for each module other than `core` that the file
  -- imports; empty on the single-file path.  An unbound name found here needs to be
  -- imported by name, not respelled.
  importedModuleValues : List (String, List String),
  -- (alias, module id) of every `import m as A`
  aliasModules : List (String, String),
  -- the module's bare-name ladder
  bareScope : NameScope,
  -- a module's export surface by id, for an ambiguity's remedy
  exportsOf : String -> Option ModuleExports,
  aliasAbstractCtor : NameIndex String,
  -- `typeOnlyCtorRows`
  typeOnlyCtorTable : NameIndex (String, String),
  -- `refusedAbstractCtors`
  refusedCtors : NameSet,
  -- the internal externs this module may not name; empty for a trusted one
  internalGuard : NameSet,
  internalClass : TrustClass,
  -- the did-you-mean pools, each built by the first lookup that needs it
  sugValuesMemo : Ref (Option SugPool),
  sugTypesMemo : Ref (Option SugPool),
  sugCtorsMemo : Ref (Option SugPool),
  -- the file's own top-level values, without the prelude's and the imported ones
  localValues : NameSet,
}
-- The guarded primitive the occurrence [n] resolves to, by the primitive's own
-- name.  An occurrence is judged by the declaration its scope answers with, not
-- by its spelling (docs/spec/SHADOW-SEMANTICS.md L2, L3): a definition or an
-- `extern` a module declares under a primitive's spelling is not one.
export
guardedPrimitive : Env -> String -> Option String
guardedPrimitive env n
  | nsSize env.internalGuard == 0 = None
  | otherwise = match occurrenceBinding env.bareScope n
    Some (Bound _ i) =>
      let (Ident _ _ name) = i
      let guarded = identModule i == "runtime" && nsHas name env.internalGuard
      if guarded then Some name else None
    _ => None

-- Build the field-name -> owners index from the flat (field, owner) multimap,
-- each bucket in registration order: the rows are walked last first and each
-- owner prepended.  Built once per `Env` and only read afterwards.
export
buildFieldOwnerIndex : List (String, (String, String)) ->
  HM.HashMap String (List (String, String))
buildFieldOwnerIndex pairs =
  let table = HM.new ()
  indexOwners (reverseL pairs) table
  table

indexOwners : List (String, (String, String)) ->
  HM.HashMap String (List (String, String)) ->
  Unit
indexOwners [] _ = ()
indexOwners ((f, owner) :: rest) table =
  HM.insertInPlace f (owner :: optionOr [] (HM.get f table)) table
  indexOwners rest table

-- the owners registered for a field name in the field-owner multimap.
-- One index probe (see `buildFieldOwnerIndex`), NOT the per-mention
-- O(fields) scan (#984).  `opBump` makes this probe VISIBLE to the
-- perf gate's op-count arm (#884): the widerecords shape's resolve-op grade now
-- covers `ownersOf` — one counted op per field mention, so the FIXED path reads
-- LINEAR, while a regression that scans (or returns a superlinear owners list)
-- lifts the resolve-op ratio superlinear and the gate goes red (#880).
export
ownersOf : String ->
  HM.HashMap String (List (String, String)) ->
  List (String, String)
ownersOf field idx =
  opBump ()
  match HM.get field idx
    Some owners => owners
    None => []

-- ── the lexical scope of locally-bound value names ─────────────────────────
-- The walk membership-tests `scope` on EVERY variable reference (checkVar /
-- lookupValue), and a reference to a NON-local name — every top-level function
-- call, for one — scans it to completion (never matching) before falling
-- through to env.values.  As a bare `List String` (an O(scope) `contains`) that
-- made resolve O(references × scope-size): the residual quadratic,
-- the peer of testing `env.values` by a set.  So `Scope` carries BOTH:
--   * `names` — the binding-order list (duplicates and all), consumed ONLY by
--     suggestName's did-you-mean, which tries local names first.  Preserved
--     verbatim so suggestions stay byte-identical.
--   * `mem`   — the O(log n) membership set (`omHasKey`), which every
--     `contains n scope` now consults instead.  (`omHasKey` also does not bump
--     the perf op-counter the way `contains` does, so the #78 scan drops off
--     the OP arm of diff_compiler_perf_scaling.sh too — see its scoperefs shape.)
public export data Scope = Scope (List String) (OrdMap Unit)

export
emptyScope : Scope
emptyScope = Scope [] omEmpty

-- build a scope from a flat list of just-bound names (decl-level / initial scopes)
export
mkScope : List String -> Scope
mkScope ns = Scope ns (omFromNames ns omEmpty)

-- the in-scope names in binding order (most-recent first), for suggestion ranking
export
scopeNames : Scope -> List String
scopeNames (Scope ns _) = ns

-- O(log n) membership — the replacement for `contains n scope`
export
scopeMem : String -> Scope -> Bool
scopeMem n (Scope _ mem) = omHasKey n mem

-- extend with newly-bound names (prepend, mirroring the old `ns ++ scope`)
export
scopeExtend : List String -> Scope -> Scope
scopeExtend ns (Scope names mem) = Scope (ns ++ names) (omFromNames ns mem)

-- extend with a single name (mirroring the old `n :: scope`)
export
scopeAdd : String -> Scope -> Scope
scopeAdd n (Scope names mem) = Scope (n :: names) (omInsert n () mem)

export
lookupValue : Env -> Scope -> String -> Bool
lookupValue env scope n = scopeMem n scope || moduleBindsValue env n

export
moduleBindsValue : Env -> String -> Bool
moduleBindsValue env n = hasValue env n || hasCtor env n || nsHas n env.imported

-- Whether [n] is in the scope's values, types or constructors: the module's
-- own layer, then the prelude's.
export
hasValue : Env -> String -> Bool
hasValue env n = nsHas n env.values || nsHas n env.preludeValues

export
hasType : Env -> String -> Bool
hasType env n = nsHas n env.types || nsHas n env.preludeTypes

export
hasCtor : Env -> String -> Bool
hasCtor env n = nsHas n env.ctors || nsHas n env.preludeCtors

-- The names of a module layer over a prelude layer, as the one sorted key list
-- a merged map would give.
export
layerKeys : NameSet -> NameSet -> List String
layerKeys own prelude =
  omKeys (omFromNames (nsNames own) (omFromNames (nsNames prelude) omEmpty))

-- True when `n` resolves to a binding that belongs to the file doing the
-- lookup itself — a local scope binder (lambda/let/pattern), or this file's
-- own top-level definition (`env.localValues`) — rather than the prelude or
-- another module. Used to keep `UnboundQualifiedElsewhere`'s "resolves
-- elsewhere" claim honest: a bare name that only resolves THIS way is not
-- "elsewhere" at all.
export
localBinding : Env -> Scope -> String -> Bool
localBinding env scope n = scopeMem n scope || nsHas n env.localValues

-- ── the did-you-mean candidate pool (#1016) ───────────────────────────────
-- The names of a program's scope as an index of their letters, and the answer to
-- each name already looked up in it.  Scoring every name in scope for each unbound
-- name would be O(unbound × in-scope) on the diagnostics path the LSP recomputes on
-- every keystroke.
public export data SugPool = SugPool TypoIndex (Ref (OrdMap (Option String)))
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Ident" true) (mem "identModule" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false) (mem "NameSet" false) (mem "nsHas" false) (mem "nsSize" false) (mem "nsNames" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("frontend" "typo_index") ((mem "TypoIndex" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameBinding" true) (mem "NameScope" false) (mem "occurrenceBinding" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" false))))
(DData Public "Env" () ((variant "Env" (ConNamed (field "values" (TyCon "NameSet")) (field "types" (TyCon "NameSet")) (field "ctors" (TyCon "NameSet")) (field "preludeValues" (TyCon "NameSet")) (field "preludeTypes" (TyCon "NameSet")) (field "preludeCtors" (TyCon "NameSet")) (field "fieldOwnersIdx" (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "interfaces" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ifaceMethods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "effects" (TyApp (TyCon "List") (TyCon "String"))) (field "imported" (TyCon "NameSet")) (field "importedModuleValues" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "aliasModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "bareScope" (TyCon "NameScope")) (field "exportsOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports")))) (field "aliasAbstractCtor" (TyApp (TyCon "NameIndex") (TyCon "String"))) (field "typeOnlyCtorTable" (TyApp (TyCon "NameIndex") (TyTuple (TyCon "String") (TyCon "String")))) (field "refusedCtors" (TyCon "NameSet")) (field "internalGuard" (TyCon "NameSet")) (field "internalClass" (TyCon "TrustClass")) (field "sugValuesMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "SugPool")))) (field "sugTypesMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "SugPool")))) (field "sugCtorsMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "SugPool")))) (field "localValues" (TyCon "NameSet"))))) ())
(DTypeSig true "guardedPrimitive" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "guardedPrimitive" ((PVar "env") (PVar "n")) (EIf (EBinOp "==" (EApp (EVar "nsSize") (EFieldAccess (EVar "env") "internalGuard")) (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "occurrenceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "n")) (arm (PCon "Some" (PCon "Bound" PWild (PVar "i"))) () (EBlock (DoLet false false (PCon "Ident" PWild PWild (PVar "name")) (EVar "i")) (DoLet false false (PVar "guarded") (EBinOp "&&" (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (ELit (LString "runtime"))) (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "env") "internalGuard")))) (DoExpr (EIf (EVar "guarded") (EApp (EVar "Some") (EVar "name")) (EVar "None"))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "buildFieldOwnerIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "buildFieldOwnerIndex" ((PVar "pairs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "HM.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "indexOwners") (EApp (EVar "reverseL") (EVar "pairs"))) (EVar "table"))) (DoExpr (EVar "table"))))
(DTypeSig false "indexOwners" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyCon "Unit"))))
(DFunDef false "indexOwners" ((PList) PWild) (ELit LUnit))
(DFunDef false "indexOwners" ((PCons (PTuple (PVar "f") (PVar "owner")) (PVar "rest")) (PVar "table")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "f")) (EBinOp "::" (EVar "owner") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "HM.get") (EVar "f")) (EVar "table"))))) (EVar "table"))) (DoExpr (EApp (EApp (EVar "indexOwners") (EVar "rest")) (EVar "table")))))
(DTypeSig true "ownersOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ownersOf" ((PVar "field") (PVar "idx")) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "HM.get") (EVar "field")) (EVar "idx")) (arm (PCon "Some" (PVar "owners")) () (EVar "owners")) (arm (PCon "None") () (EListLit))))))
(DData Public "Scope" () ((variant "Scope" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) ())
(DTypeSig true "emptyScope" (TyCon "Scope"))
(DFunDef false "emptyScope" () (EApp (EApp (EVar "Scope") (EListLit)) (EVar "omEmpty")))
(DTypeSig true "mkScope" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Scope")))
(DFunDef false "mkScope" ((PVar "ns")) (EApp (EApp (EVar "Scope") (EVar "ns")) (EApp (EApp (EVar "omFromNames") (EVar "ns")) (EVar "omEmpty"))))
(DTypeSig true "scopeNames" (TyFun (TyCon "Scope") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "scopeNames" ((PCon "Scope" (PVar "ns") PWild)) (EVar "ns"))
(DTypeSig true "scopeMem" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyCon "Bool"))))
(DFunDef false "scopeMem" ((PVar "n") (PCon "Scope" PWild (PVar "mem"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "mem")))
(DTypeSig true "scopeExtend" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "scopeExtend" ((PVar "ns") (PCon "Scope" (PVar "names") (PVar "mem"))) (EApp (EApp (EVar "Scope") (EBinOp "++" (EVar "ns") (EVar "names"))) (EApp (EApp (EVar "omFromNames") (EVar "ns")) (EVar "mem"))))
(DTypeSig true "scopeAdd" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "scopeAdd" ((PVar "n") (PCon "Scope" (PVar "names") (PVar "mem"))) (EApp (EApp (EVar "Scope") (EBinOp "::" (EVar "n") (EVar "names"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "mem"))))
(DTypeSig true "lookupValue" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "lookupValue" ((PVar "env") (PVar "scope") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "scopeMem") (EVar "n")) (EVar "scope")) (EApp (EApp (EVar "moduleBindsValue") (EVar "env")) (EVar "n"))))
(DTypeSig true "moduleBindsValue" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "moduleBindsValue" ((PVar "env") (PVar "n")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "hasValue") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "n"))) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "imported"))))
(DTypeSig true "hasValue" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasValue" ((PVar "env") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "values")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "preludeValues"))))
(DTypeSig true "hasType" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasType" ((PVar "env") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "types")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "preludeTypes"))))
(DTypeSig true "hasCtor" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasCtor" ((PVar "env") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "ctors")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "preludeCtors"))))
(DTypeSig true "layerKeys" (TyFun (TyCon "NameSet") (TyFun (TyCon "NameSet") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "layerKeys" ((PVar "own") (PVar "prelude")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EVar "nsNames") (EVar "own"))) (EApp (EApp (EVar "omFromNames") (EApp (EVar "nsNames") (EVar "prelude"))) (EVar "omEmpty")))))
(DTypeSig true "localBinding" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "localBinding" ((PVar "env") (PVar "scope") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "scopeMem") (EVar "n")) (EVar "scope")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "localValues"))))
(DData Public "SugPool" () ((variant "SugPool" (ConPos (TyCon "TypoIndex") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Ident" true) (mem "identModule" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false) (mem "NameSet" false) (mem "nsHas" false) (mem "nsSize" false) (mem "nsNames" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "opcount") ((mem "opBump" false))))
(DUse false (UseGroup ("frontend" "typo_index") ((mem "TypoIndex" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameBinding" true) (mem "NameScope" false) (mem "occurrenceBinding" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" false))))
(DData Public "Env" () ((variant "Env" (ConNamed (field "values" (TyCon "NameSet")) (field "types" (TyCon "NameSet")) (field "ctors" (TyCon "NameSet")) (field "preludeValues" (TyCon "NameSet")) (field "preludeTypes" (TyCon "NameSet")) (field "preludeCtors" (TyCon "NameSet")) (field "fieldOwnersIdx" (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "interfaces" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ifaceMethods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "effects" (TyApp (TyCon "List") (TyCon "String"))) (field "imported" (TyCon "NameSet")) (field "importedModuleValues" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "aliasModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "bareScope" (TyCon "NameScope")) (field "exportsOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports")))) (field "aliasAbstractCtor" (TyApp (TyCon "NameIndex") (TyCon "String"))) (field "typeOnlyCtorTable" (TyApp (TyCon "NameIndex") (TyTuple (TyCon "String") (TyCon "String")))) (field "refusedCtors" (TyCon "NameSet")) (field "internalGuard" (TyCon "NameSet")) (field "internalClass" (TyCon "TrustClass")) (field "sugValuesMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "SugPool")))) (field "sugTypesMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "SugPool")))) (field "sugCtorsMemo" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "SugPool")))) (field "localValues" (TyCon "NameSet"))))) ())
(DTypeSig true "guardedPrimitive" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "guardedPrimitive" ((PVar "env") (PVar "n")) (EIf (EBinOp "==" (EApp (EVar "nsSize") (EFieldAccess (EVar "env") "internalGuard")) (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "occurrenceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "n")) (arm (PCon "Some" (PCon "Bound" PWild (PVar "i"))) () (EBlock (DoLet false false (PCon "Ident" PWild PWild (PVar "name")) (EVar "i")) (DoLet false false (PVar "guarded") (EBinOp "&&" (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (ELit (LString "runtime"))) (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "env") "internalGuard")))) (DoExpr (EIf (EVar "guarded") (EApp (EVar "Some") (EVar "name")) (EVar "None"))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "buildFieldOwnerIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "buildFieldOwnerIndex" ((PVar "pairs")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "HM.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "indexOwners") (EApp (EVar "reverseL") (EVar "pairs"))) (EVar "table"))) (DoExpr (EVar "table"))))
(DTypeSig false "indexOwners" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyCon "Unit"))))
(DFunDef false "indexOwners" ((PList) PWild) (ELit LUnit))
(DFunDef false "indexOwners" ((PCons (PTuple (PVar "f") (PVar "owner")) (PVar "rest")) (PVar "table")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "f")) (EBinOp "::" (EVar "owner") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "HM.get") (EVar "f")) (EVar "table"))))) (EVar "table"))) (DoExpr (EApp (EApp (EVar "indexOwners") (EVar "rest")) (EVar "table")))))
(DTypeSig true "ownersOf" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ownersOf" ((PVar "field") (PVar "idx")) (EBlock (DoExpr (EApp (EVar "opBump") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "HM.get") (EVar "field")) (EVar "idx")) (arm (PCon "Some" (PVar "owners")) () (EVar "owners")) (arm (PCon "None") () (EListLit))))))
(DData Public "Scope" () ((variant "Scope" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) ())
(DTypeSig true "emptyScope" (TyCon "Scope"))
(DFunDef false "emptyScope" () (EApp (EApp (EVar "Scope") (EListLit)) (EVar "omEmpty")))
(DTypeSig true "mkScope" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Scope")))
(DFunDef false "mkScope" ((PVar "ns")) (EApp (EApp (EVar "Scope") (EVar "ns")) (EApp (EApp (EVar "omFromNames") (EVar "ns")) (EVar "omEmpty"))))
(DTypeSig true "scopeNames" (TyFun (TyCon "Scope") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "scopeNames" ((PCon "Scope" (PVar "ns") PWild)) (EVar "ns"))
(DTypeSig true "scopeMem" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyCon "Bool"))))
(DFunDef false "scopeMem" ((PVar "n") (PCon "Scope" PWild (PVar "mem"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "mem")))
(DTypeSig true "scopeExtend" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "scopeExtend" ((PVar "ns") (PCon "Scope" (PVar "names") (PVar "mem"))) (EApp (EApp (EVar "Scope") (EBinOp "++" (EVar "ns") (EVar "names"))) (EApp (EApp (EVar "omFromNames") (EVar "ns")) (EVar "mem"))))
(DTypeSig true "scopeAdd" (TyFun (TyCon "String") (TyFun (TyCon "Scope") (TyCon "Scope"))))
(DFunDef false "scopeAdd" ((PVar "n") (PCon "Scope" (PVar "names") (PVar "mem"))) (EApp (EApp (EVar "Scope") (EBinOp "::" (EVar "n") (EVar "names"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "mem"))))
(DTypeSig true "lookupValue" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "lookupValue" ((PVar "env") (PVar "scope") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "scopeMem") (EVar "n")) (EVar "scope")) (EApp (EApp (EVar "moduleBindsValue") (EVar "env")) (EVar "n"))))
(DTypeSig true "moduleBindsValue" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "moduleBindsValue" ((PVar "env") (PVar "n")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "hasValue") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "n"))) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "imported"))))
(DTypeSig true "hasValue" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasValue" ((PVar "env") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "values")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "preludeValues"))))
(DTypeSig true "hasType" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasType" ((PVar "env") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "types")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "preludeTypes"))))
(DTypeSig true "hasCtor" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasCtor" ((PVar "env") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "ctors")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "preludeCtors"))))
(DTypeSig true "layerKeys" (TyFun (TyCon "NameSet") (TyFun (TyCon "NameSet") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "layerKeys" ((PVar "own") (PVar "prelude")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EVar "nsNames") (EVar "own"))) (EApp (EApp (EVar "omFromNames") (EApp (EVar "nsNames") (EVar "prelude"))) (EVar "omEmpty")))))
(DTypeSig true "localBinding" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "localBinding" ((PVar "env") (PVar "scope") (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "scopeMem") (EVar "n")) (EVar "scope")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "localValues"))))
(DData Public "SugPool" () ((variant "SugPool" (ConPos (TyCon "TypoIndex") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
