# META
source_lines=412
stages=DESUGAR,MARK
# SOURCE
-- The impl entries of the program: grouping by method, narrowing to the entry a
-- site means, and the symbol each one is emitted under.

import backend.emit_support.{implEntryDeclaredArity}
import backend.impl_groups.{ImplClauseGroup}
import backend.llvm_emit_shapes.{clauseArity}
import backend.llvm_emit_state.{
  Emit, MethodImpls(..), emitHalfProgram, ImplGroup(..)
}
import backend.llvm_symbol_names as LN
import frontend.ast.{Pat}
import ir.core_ir.{
  CExpr, entryTag, CImplEntry(..), CImplBody(..), ImplSym(..), entryBody,
  entryIdentity, entryKey, entryMethod
}
import list.{head}
import support.ordmap.{
  OrdMap, omInsert, omLookup, omHasKey, omFromNames, omMapValues, omEmpty
}
import support.symbol_encoding.{encodeComponent}
import support.symbol_origin.{SymbolOrigin(..)}
import support.util.{reverseL, filterList, anyList, startsWith, dedupBy}

-- The declared arity of a method named by a bare head (a `CVar` naming an interface
-- method, which arg-tag dispatch serves): the declared arity its impl entries carry.
export
bareMethodDeclaredArity : Emit -> String -> Int
bareMethodDeclaredArity e method = match (methodImpls e method).inOrder
  ent :: _ => implEntryDeclaredArity ent
  [] => 0

-- the DECLARATION word of the interface an impl entry implements: the qualified
-- `ifaceWordOf` word both entry kinds carry.  It is also
-- the word a `CMethod` occurrence carries for the interface it resolved to, so the
-- two compare with `==` (`narrowImplsByIface`).
export
implEntryIfaceWord : CImplEntry -> String
implEntryIfaceWord (CImplEntry _ _ _ (CImplTagged _ _ iface _ _ _ _)) = iface
implEntryIfaceWord (CImplEntry _ _ _ (CImplDefault ifaceWord _ _ _ _ _ _)) =
  ifaceWord

noMethodImpls : MethodImpls
noMethodImpls = MethodImpls { inOrder = [], byKey = omEmpty }

methodImplsOf : List CImplEntry -> MethodImpls
methodImplsOf newestFirst =
  let kept = dedupBy entryIdentity newestFirst
  let keyed ent = (entryKey ent, ent)
  MethodImpls {
    inOrder = reverseL kept,
    byKey = groupReversed (map keyed kept),
  }

-- the values of each key of [pairs], in the reverse of their order there
groupReversed : List (String, a) -> OrdMap (List a)
groupReversed pairs =
  fold
    (acc (k, v) => omInsert k (v :: optionOr [] (omLookup k acc)) acc)
    omEmpty
    pairs

export
installImplIndex : Emit -> List CImplEntry -> Unit
installImplIndex e entries =
  let newestFirst = groupReversed (map (ent => (entryMethod ent, ent)) entries)
  e.implsByMethod := Some (omMapValues methodImplsOf newestFirst)

-- [method]'s impl entries.  The index is the only path to them.
methodImpls : Emit -> String -> MethodImpls
methodImpls e method = match !e.implsByMethod
  Some m => optionOr noMethodImpls (omLookup method m)
  None => panic "llvm: implsByMethod read before install (internal error)"

-- the candidates of the interface a `CMethod` resolved to (`""`: no interface was
-- recorded, and nothing is narrowed).  Two interfaces' same-spelled methods at one
-- head (#1265), or a same-spelled interface beside an inherited default (#1619), are
-- never candidates for one another.
narrowImplsByIface : String -> List CImplEntry -> List CImplEntry
narrowImplsByIface "" impls = impls
narrowImplsByIface iface impls =
  filterList (ent => implEntryIfaceWord ent == iface) impls

-- #1852: keep only the candidates whose OWN declared arity is the arity the call
-- site was resolved at.  Two unrelated interfaces may declare the same-spelled
-- method at DIFFERENT arity on the SAME receiver head
-- (`impl IA Int` with `szK : a -> Int`, `impl IZ Int` with `szK : b -> Int -> Int`);
-- both entries stamp the bare route word `"Int"`, so the route word alone cannot
-- tell them apart.
--
-- The occurrence's carried site arity is independent of the number of supplied
-- arguments.  Compare it with each entry's interface DECLARATION arity; the
-- entry's own parameter count remains the saturation ruler after the tag selects
-- that entry.  No match stays empty because the occurrence scalar is
-- authoritative: restoring the whole bare-name list lets the first-loaded entry
-- win at every site.
narrowImplsByArity : List CImplEntry -> Int -> List CImplEntry
narrowImplsByArity impls siteArity =
  filterList (ent => implEntryDeclaredArity ent == siteArity) impls

-- the single entry an RKey route names: the entry of `method` filed under the
-- route's word, which is always the selected instance's canonical key (a general
-- instance's included).  None ⇒ the route named an instance not in the program (an
-- internal error — the typechecker only stamps words it selected an instance for).
export
implForSite : Emit -> String -> String -> String -> Int -> Option CImplEntry
implForSite e method iface tag siteArity =
  let atKey = optionOr [] (omLookup tag (methodImpls e method).byKey)
  head (narrowImplsByArity (narrowImplsByIface iface atKey) siteArity)

-- the lifted LLVM name of an inherited default's per-instance body:
-- `mdk_default_<iface>_<method>_<instance key>`.  It is keyed by the interface that
-- declared the default AND the instance that inherits it, so two interfaces' defaults
-- for one method spelling at one type (#1265) are two symbols, and no two instances
-- share one.  The encoded interface and key words are the entry's stamp.
implDefaultFnName : ImplSym -> String -> String
implDefaultFnName (ImplSym _ ifaceTag keyTag) method =
  LN.llvmName (LN.LDefaultMethod ifaceTag method keyTag)

defaultFnPrefix : String
defaultFnPrefix = "mdk.default."

-- the lifted LLVM name of a tagged impl method: `mdk_impl_<symTag>_<method>`.
-- [tag] is the entry's stamped symbol tag, already a legal identifier, and method
-- names are alphanumeric identifiers (an operator like `+` is a `CBinPrim`, never a
-- method name here), so the concatenation is a legal LLVM symbol -- clang would
-- reject it loudly otherwise, which the gate catches.
implFnName : String -> String -> String
implFnName tag method = LN.llvmName (LN.LImplMethod tag method)

-- The exact impl symbols exported by a standalone prelude object: the stamps of
-- the prelude lowered on its own.  A later program can add a same-(method, head)
-- impl, changing the whole-program answer; the program half lowers with these rows
-- as pins (`core_ir_lower.lowerProgramEmitChecked`), which is what keeps references
-- to the already-compiled object linkable.  The index is built once in
-- O(entries log entries).
export
-- [ownImpls] is the prelude's own declared-impl table (`core_ir_lower.
-- ifaceImplHeadTable`): an inherited default's entry is prelude code only for a
-- PRELUDE instance -- the table lowered alone still lists the program's instances
-- as inheritors of a prelude interface's default, and those entries are the
-- program's to define.
preludeImplSymbols : List (String, String, String, String) ->
  List CImplEntry ->
  List (String, String, String)
preludeImplSymbols ownImpls entries =
  let own = omFromNames (map (row => implHeadRowKey row) ownImpls) omEmpty
  preludeImplSymbolsGo own entries omEmpty

implHeadRowKey : (String, String, String, String) -> String
implHeadRowKey (_, _, _, key) = key

preludeImplSymbolsGo : OrdMap Unit ->
  List CImplEntry ->
  OrdMap Unit ->
  List (String, String, String)
preludeImplSymbolsGo _ [] _ = []
preludeImplSymbolsGo own (ent :: rest) seen =
  let method = entryMethod ent
  let key = entryKey ent
  let implKey = preludeImplPairKey method key
  if omHasKey implKey seen || not (preludeOwnsEntry own ent) then
    preludeImplSymbolsGo own rest seen
  else
    (method, key, implEntrySymTag ent)
      :: preludeImplSymbolsGo own rest (omInsert implKey () seen)

-- a supplied method is prelude code wherever it appears; an inherited default only
-- for a prelude instance
preludeOwnsEntry : OrdMap Unit -> CImplEntry -> Bool
preludeOwnsEntry _ (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ _)) = True
preludeOwnsEntry own (CImplEntry _ _ _ (CImplDefault _ _ key _ _ _ _)) =
  omHasKey key own

preludeImplPairKey : String -> String -> String
preludeImplPairKey method identity = "\{method}\n\{identity}"

-- the lifted define an entry's calls target: `mdk_impl_<symTag>_<method>` for a
-- supplied method, `mdk_default_...` for an inherited default's per-instance body.
-- Both read the entry's stamp.
export
implEntryFnName : Emit -> String -> CImplEntry -> String
implEntryFnName e method (CImplEntry _ _ _ (CImplTagged _ _ _ (ImplSym tag _ _) _ _ _)) =
  let byMethod = optionOr omEmpty (omLookup tag !e.implNames)
  match omLookup method byMethod
    Some name => name
    None =>
      let name = implFnName tag method
      e.implNames := omInsert tag (omInsert method name byMethod) !e.implNames
      name
implEntryFnName e method (CImplEntry _ _ _ (CImplDefault _ _ _ (sym@(ImplSym _ iface key)) _ _ _)) =
  let byMethod = optionOr omEmpty (omLookup iface !e.defaultNames)
  let byKey = optionOr omEmpty (omLookup method byMethod)
  match omLookup key byKey
    Some name => name
    None =>
      let name = implDefaultFnName sym method
      e.defaultNames :=
        omInsert
          iface
          (omInsert method (omInsert key name byKey) byMethod)
          !e.defaultNames
      name

-- the stamped symbol tag of an entry of either kind
implEntrySymTag : CImplEntry -> String
implEntrySymTag (CImplEntry _ _ _ (CImplTagged _ _ _ (ImplSym tag _ _) _ _ _)) =
  tag
implEntrySymTag (CImplEntry _ _ _ (CImplDefault _ _ _ (ImplSym tag _ _) _ _ _)) =
  tag

-- does the prelude object define the impl of [method] at canonical key [key]?
preludeImplSym : Emit -> String -> String -> Option String
preludeImplSym e method key = do
  byKey <- omLookup method e.input.preludeImplIndex
  omLookup key byKey

-- the method names of the program's tagged impls.  A bare CVar naming one of these,
-- applied to args, is an arg-position dispatch site (return-position methods are
-- CMethod nodes, never a bare applied CVar — so this set is exactly the
-- arg-dispatched methods at a call site).  `installImplMethodSet` dedups it into
-- `e.implMethodSet`; RUN-EMIT-003 retired the `dedupS`-rebuilding list form.
taggedMethodNames : List CImplEntry -> List String
taggedMethodNames entries = map entryMethod entries

-- #990: the tagged-impl method NAMES as an OrdMap membership set, built once in
-- emitProgram.  `isImplMethod` (emitVar/emitApp, PER bare-CVar / saturated-app site)
-- called `contains name (implMethodNames e)`, which REBUILT the O(N) `dedupS` (itself
-- O(N²)) on every call — O(sites · N²) on dispatch-heavy code.  `omFromNames` dedups
-- via map insertion (O(N log N)); membership is then O(log N) and the deduped rebuild
-- is gone.  Same set as `contains … (dedupS (taggedMethodNames …))`, so byte-identical.
-- RUN-EMIT-003: the list-scan second path is RETIRED — the set is installed on the
-- one `Emit` construction path, so `None` is a broken invariant.
export
installImplMethodSet : Emit -> List CImplEntry -> Unit
installImplMethodSet e entries =
  e.implMethodSet := Some (omFromNames (taggedMethodNames entries) omEmpty)

export
isImplMethod : Emit -> String -> Bool
isImplMethod e name = match !e.implMethodSet
  Some m => omHasKey name m
  None => panic "llvm: implMethodSet read before install (internal error)"

-- the parameter patterns + body of an impl entry (CImplTagged or CImplDefault).
export
implPats : CImplEntry -> List Pat
implPats (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ pats _)) = pats
implPats (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ pats _)) = pats

implEntryPositions : CImplEntry -> List Int
implEntryPositions (CImplEntry _ _ _ (CImplTagged _ _ _ _ positions _ _)) =
  positions
implEntryPositions (CImplEntry _ _ _ (CImplDefault _ _ _ _ positions _ _)) =
  positions

-- the entries a site of [name] can reach: its interface's, at its arity
siteImpls : Emit -> String -> String -> Int -> List CImplEntry
siteImpls e name iface siteArity =
  narrowImplsByArity
    (narrowImplsByIface iface (methodImpls e name).inOrder)
    siteArity

export
foreignImplKey : String -> String -> String
foreignImplKey method key = "\{method}\n\{key}"

export
foreignImplGroup : Emit -> ImplGroup -> Bool
foreignImplGroup e (ImplGroup method _ key _ _ _ _ _) =
  omHasKey (foreignImplKey method key) e.foreignImpls

export
hiddenImplGroup : Emit -> ImplGroup -> Bool
hiddenImplGroup e (ImplGroup method _ key _ _ _ _ _) =
  e.input.emitHalf == emitHalfProgram && hasPreludeImpl e method key

hasPreludeImpl : Emit -> String -> String -> Bool
hasPreludeImpl e method key = isSome (preludeImplSym e method key)

-- the impl groups of one method, in program order.
implGroupsForMethod : Emit -> String -> List ImplGroup
implGroupsForMethod e method = filterGroupsByMethod method !e.implGroups

export
implGroupsForMethodArity : Emit -> String -> String -> Int -> List ImplGroup
implGroupsForMethodArity e method iface siteArity =
  let entries = siteImpls e method iface siteArity
  filterGroupsForEntries e method entries (implGroupsForMethod e method)

filterGroupsForEntries : Emit ->
  String ->
  List CImplEntry ->
  List ImplGroup ->
  List ImplGroup
filterGroupsForEntries e method entries groups = go groups
  where
    go [] = []
    go (g :: rest) =
      if anyList
        (entry => implEntryFnName e method entry == groupFnName g)
        entries then
        g :: go rest
      else
        go rest

filterGroupsByMethod : String -> List ImplGroup -> List ImplGroup
filterGroupsByMethod _ [] = []
filterGroupsByMethod method (g :: rest)
  | groupMethodOf g == method = g :: filterGroupsByMethod method rest
  | otherwise = filterGroupsByMethod method rest

export
groupTag : ImplGroup -> String
groupTag (ImplGroup _ tag _ _ _ _ _ _) = tag

-- the symbol of the group's lifted define (see `implEntryFnName`)
export
groupFnName : ImplGroup -> String
groupFnName (ImplGroup _ _ _ _ _ _ _ fname) = fname

-- is this group an inherited default's per-instance body?
export
groupInherits : ImplGroup -> Bool
groupInherits g = startsWith defaultFnPrefix (groupFnName g)

export
groupMethodOf : ImplGroup -> String
groupMethodOf (ImplGroup m _ _ _ _ _ _ _) = m

export
groupPositionsOf : ImplGroup -> List Int
groupPositionsOf (ImplGroup _ _ _ _ p _ _ _) = p

export
groupKey : ImplGroup -> String
groupKey (ImplGroup _ _ key _ _ _ _ _) = key

export
groupClauses : ImplGroup -> List (List Pat, CExpr)
groupClauses (ImplGroup _ _ _ _ _ _ clauses _) = clauses

-- The arity resolved for this group's `define`: the single number every
-- saturating call site consults rather than re-derives (#1818).
-- Callers read this field and never recompute it.
export
groupArity : ImplGroup -> Int
groupArity (ImplGroup _ _ _ _ _ arity _ _) = arity

export
headGroup : List ImplGroup -> ImplGroup
headGroup (g :: _) = g
headGroup [] = panic "llvm: no impl group for arg-tag dispatch"

-- the discriminating arg position (first dispatch position; default 0 — for a
-- single-position method like `eq` the head suffices, both args share the type).
export
headPos : List Int -> Int
headPos (p :: _) = p
headPos [] = 0

-- #2726: the gensym scope of an impl group — its OWN emitted symbol, prefixed so
-- the marker reads as what it is (`impl:List_eq`) and can never be confused with
-- a module id.  The LLVM name form uses `.` in place of the `:`.
export
implGroupScope : ImplGroup -> String
implGroupScope (ImplGroup method _ key _ _ _ _ _) =
  "impl.\{encodeComponent key}.\{encodeComponent method}"

-- the origin an impl group's symbols are reported at
export
implGroupOrigin : ImplGroup -> SymbolOrigin
implGroupOrigin g =
  SymbolOrigin "impl \{groupMethodOf g} for \{groupTag g}" "" 0 0

export
indexImplGroupEntries : List CImplEntry ->
  Int ->
  OrdMap CImplEntry ->
  OrdMap CImplEntry
indexImplGroupEntries [] _ acc = acc
indexImplGroupEntries (entry :: rest) i acc =
  indexImplGroupEntries rest (i + 1) (omInsert (intToString i) entry acc)

export
resolveImplGroup : Emit -> OrdMap CImplEntry -> ImplClauseGroup -> ImplGroup
resolveImplGroup e index group =
  let entries =
    map
      (i =>
        optionOrPanic
          "llvm: invalid impl group ordinal"
          (omLookup (intToString i) index))
      group.indices
  match entries
    ent :: _ =>
      let clauses = map (entry => (implPats entry, entryBody entry)) entries
      ImplGroup
        group.method
        (entryTag ent)
        group.key
        (implEntrySymTag ent)
        (implEntryPositions ent)
        (clauseArity clauses)
        clauses
        (implEntryFnName e group.method ent)
    [] => panic "llvm: empty impl group"

-- each group keyed by its position
export
numberGroups : Int -> List ImplGroup -> List (String, ImplGroup)
numberGroups _ [] = []
numberGroups i (g :: rest) = (intToString i, g) :: numberGroups (i + 1) rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "implEntryDeclaredArity" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "clauseArity" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false) (mem "MethodImpls" true) (mem "emitHalfProgram" false) (mem "ImplGroup" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "entryTag" false) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "ImplSym" true) (mem "entryBody" false) (mem "entryIdentity" false) (mem "entryKey" false) (mem "entryMethod" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omMapValues" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "anyList" false) (mem "startsWith" false) (mem "dedupBy" false))))
(DTypeSig true "bareMethodDeclaredArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "bareMethodDeclaredArity" ((PVar "e") (PVar "method")) (EMatch (EFieldAccess (EApp (EApp (EVar "methodImpls") (EVar "e")) (EVar "method")) "inOrder") (arm (PCons (PVar "ent") PWild) () (EApp (EVar "implEntryDeclaredArity") (EVar "ent"))) (arm (PList) () (ELit (LInt 0)))))
(DTypeSig true "implEntryIfaceWord" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryIfaceWord" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild (PVar "iface") PWild PWild PWild PWild))) (EVar "iface"))
(DFunDef false "implEntryIfaceWord" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" (PVar "ifaceWord") PWild PWild PWild PWild PWild PWild))) (EVar "ifaceWord"))
(DTypeSig false "noMethodImpls" (TyCon "MethodImpls"))
(DFunDef false "noMethodImpls" () (ERecordCreate "MethodImpls" ((fa "inOrder" (EListLit)) (fa "byKey" (EVar "omEmpty")))))
(DTypeSig false "methodImplsOf" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "MethodImpls")))
(DFunDef false "methodImplsOf" ((PVar "newestFirst")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "dedupBy") (EVar "entryIdentity")) (EVar "newestFirst"))) (DoLet false true (PVar "keyed") (ELam ((PVar "ent")) (ETuple (EApp (EVar "entryKey") (EVar "ent")) (EVar "ent")))) (DoExpr (ERecordCreate "MethodImpls" ((fa "inOrder" (EApp (EVar "reverseL") (EVar "kept"))) (fa "byKey" (EApp (EVar "groupReversed") (EApp (EApp (EVar "map") (EVar "keyed")) (EVar "kept")))))))))
(DTypeSig false "groupReversed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "groupReversed" ((PVar "pairs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "v") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "pairs")))
(DTypeSig true "installImplIndex" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Unit"))))
(DFunDef false "installImplIndex" ((PVar "e") (PVar "entries")) (EBlock (DoLet false false (PVar "newestFirst") (EApp (EVar "groupReversed") (EApp (EApp (EVar "map") (ELam ((PVar "ent")) (ETuple (EApp (EVar "entryMethod") (EVar "ent")) (EVar "ent")))) (EVar "entries")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implsByMethod")) (EApp (EVar "Some") (EApp (EApp (EVar "omMapValues") (EVar "methodImplsOf")) (EVar "newestFirst")))))))
(DTypeSig false "methodImpls" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "MethodImpls"))))
(DFunDef false "methodImpls" ((PVar "e") (PVar "method")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "implsByMethod")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "optionOr") (EVar "noMethodImpls")) (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "m")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: implsByMethod read before install (internal error)"))))))
(DTypeSig false "narrowImplsByIface" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "narrowImplsByIface" ((PLit (LString "")) (PVar "impls")) (EVar "impls"))
(DFunDef false "narrowImplsByIface" ((PVar "iface") (PVar "impls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ent")) (EBinOp "==" (EApp (EVar "implEntryIfaceWord") (EVar "ent")) (EVar "iface")))) (EVar "impls")))
(DTypeSig false "narrowImplsByArity" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "narrowImplsByArity" ((PVar "impls") (PVar "siteArity")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ent")) (EBinOp "==" (EApp (EVar "implEntryDeclaredArity") (EVar "ent")) (EVar "siteArity")))) (EVar "impls")))
(DTypeSig true "implForSite" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CImplEntry"))))))))
(DFunDef false "implForSite" ((PVar "e") (PVar "method") (PVar "iface") (PVar "tag") (PVar "siteArity")) (EBlock (DoLet false false (PVar "atKey") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "tag")) (EFieldAccess (EApp (EApp (EVar "methodImpls") (EVar "e")) (EVar "method")) "byKey")))) (DoExpr (EApp (EVar "head") (EApp (EApp (EVar "narrowImplsByArity") (EApp (EApp (EVar "narrowImplsByIface") (EVar "iface")) (EVar "atKey"))) (EVar "siteArity"))))))
(DTypeSig false "implDefaultFnName" (TyFun (TyCon "ImplSym") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implDefaultFnName" ((PCon "ImplSym" PWild (PVar "ifaceTag") (PVar "keyTag")) (PVar "method")) (EApp (EVar "LN.llvmName") (EApp (EApp (EApp (EVar "LN.LDefaultMethod") (EVar "ifaceTag")) (EVar "method")) (EVar "keyTag"))))
(DTypeSig false "defaultFnPrefix" (TyCon "String"))
(DFunDef false "defaultFnPrefix" () (ELit (LString "mdk.default.")))
(DTypeSig false "implFnName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implFnName" ((PVar "tag") (PVar "method")) (EApp (EVar "LN.llvmName") (EApp (EApp (EVar "LN.LImplMethod") (EVar "tag")) (EVar "method"))))
(DTypeSig true "preludeImplSymbols" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "preludeImplSymbols" ((PVar "ownImpls") (PVar "entries")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EVar "implHeadRowKey") (EVar "row")))) (EVar "ownImpls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "preludeImplSymbolsGo") (EVar "own")) (EVar "entries")) (EVar "omEmpty")))))
(DTypeSig false "implHeadRowKey" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "implHeadRowKey" ((PTuple PWild PWild PWild (PVar "key"))) (EVar "key"))
(DTypeSig false "preludeImplSymbolsGo" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeImplSymbolsGo" (PWild (PList) PWild) (EListLit))
(DFunDef false "preludeImplSymbolsGo" ((PVar "own") (PCons (PVar "ent") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "method") (EApp (EVar "entryMethod") (EVar "ent"))) (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EVar "ent"))) (DoLet false false (PVar "implKey") (EApp (EApp (EVar "preludeImplPairKey") (EVar "method")) (EVar "key"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "implKey")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "preludeOwnsEntry") (EVar "own")) (EVar "ent")))) (EApp (EApp (EApp (EVar "preludeImplSymbolsGo") (EVar "own")) (EVar "rest")) (EVar "seen")) (EBinOp "::" (ETuple (EVar "method") (EVar "key") (EApp (EVar "implEntrySymTag") (EVar "ent"))) (EApp (EApp (EApp (EVar "preludeImplSymbolsGo") (EVar "own")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "implKey")) (ELit LUnit)) (EVar "seen"))))))))
(DTypeSig false "preludeOwnsEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CImplEntry") (TyCon "Bool"))))
(DFunDef false "preludeOwnsEntry" (PWild (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "preludeOwnsEntry" ((PVar "own") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild (PVar "key") PWild PWild PWild PWild))) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "own")))
(DTypeSig false "preludeImplPairKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "preludeImplPairKey" ((PVar "method") (PVar "identity")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "identity"))) (ELit (LString ""))))
(DTypeSig true "implEntryFnName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyCon "String")))))
(DFunDef false "implEntryFnName" ((PVar "e") (PVar "method") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild (PCon "ImplSym" (PVar "tag") PWild PWild) PWild PWild PWild))) (EBlock (DoLet false false (PVar "byMethod") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "tag")) (EUnOp "!" (EFieldAccess (EVar "e") "implNames"))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "byMethod")) (arm (PCon "Some" (PVar "name")) () (EVar "name")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "implFnName") (EVar "tag")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implNames")) (EApp (EApp (EApp (EVar "omInsert") (EVar "tag")) (EApp (EApp (EApp (EVar "omInsert") (EVar "method")) (EVar "name")) (EVar "byMethod"))) (EUnOp "!" (EFieldAccess (EVar "e") "implNames"))))) (DoExpr (EVar "name"))))))))
(DFunDef false "implEntryFnName" ((PVar "e") (PVar "method") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild (PAs "sym" (PCon "ImplSym" PWild (PVar "iface") (PVar "key"))) PWild PWild PWild))) (EBlock (DoLet false false (PVar "byMethod") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EUnOp "!" (EFieldAccess (EVar "e") "defaultNames"))))) (DoLet false false (PVar "byKey") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "byMethod")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "byKey")) (arm (PCon "Some" (PVar "name")) () (EVar "name")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "implDefaultFnName") (EVar "sym")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultNames")) (EApp (EApp (EApp (EVar "omInsert") (EVar "iface")) (EApp (EApp (EApp (EVar "omInsert") (EVar "method")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "name")) (EVar "byKey"))) (EVar "byMethod"))) (EUnOp "!" (EFieldAccess (EVar "e") "defaultNames"))))) (DoExpr (EVar "name"))))))))
(DTypeSig false "implEntrySymTag" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntrySymTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild (PCon "ImplSym" (PVar "tag") PWild PWild) PWild PWild PWild))) (EVar "tag"))
(DFunDef false "implEntrySymTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild (PCon "ImplSym" (PVar "tag") PWild PWild) PWild PWild PWild))) (EVar "tag"))
(DTypeSig false "preludeImplSym" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "preludeImplSym" ((PVar "e") (PVar "method") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "method")) (EFieldAccess (EFieldAccess (EVar "e") "input") "preludeImplIndex"))) (ELam ((PVar "byKey")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "byKey")))))
(DTypeSig false "taggedMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "taggedMethodNames" ((PVar "entries")) (EApp (EApp (EVar "map") (EVar "entryMethod")) (EVar "entries")))
(DTypeSig true "installImplMethodSet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Unit"))))
(DFunDef false "installImplMethodSet" ((PVar "e") (PVar "entries")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implMethodSet")) (EApp (EVar "Some") (EApp (EApp (EVar "omFromNames") (EApp (EVar "taggedMethodNames") (EVar "entries"))) (EVar "omEmpty")))))
(DTypeSig true "isImplMethod" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isImplMethod" ((PVar "e") (PVar "name")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "implMethodSet")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "m"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: implMethodSet read before install (internal error)"))))))
(DTypeSig true "implPats" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "implPats" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") PWild))) (EVar "pats"))
(DFunDef false "implPats" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") PWild))) (EVar "pats"))
(DTypeSig false "implEntryPositions" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "implEntryPositions" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild (PVar "positions") PWild PWild))) (EVar "positions"))
(DFunDef false "implEntryPositions" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild (PVar "positions") PWild PWild))) (EVar "positions"))
(DTypeSig false "siteImpls" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CImplEntry")))))))
(DFunDef false "siteImpls" ((PVar "e") (PVar "name") (PVar "iface") (PVar "siteArity")) (EApp (EApp (EVar "narrowImplsByArity") (EApp (EApp (EVar "narrowImplsByIface") (EVar "iface")) (EFieldAccess (EApp (EApp (EVar "methodImpls") (EVar "e")) (EVar "name")) "inOrder"))) (EVar "siteArity")))
(DTypeSig true "foreignImplKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignImplKey" ((PVar "method") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DTypeSig true "foreignImplGroup" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyCon "Bool"))))
(DFunDef false "foreignImplGroup" ((PVar "e") (PCon "ImplGroup" (PVar "method") PWild (PVar "key") PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "foreignImplKey") (EVar "method")) (EVar "key"))) (EFieldAccess (EVar "e") "foreignImpls")))
(DTypeSig true "hiddenImplGroup" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyCon "Bool"))))
(DFunDef false "hiddenImplGroup" ((PVar "e") (PCon "ImplGroup" (PVar "method") PWild (PVar "key") PWild PWild PWild PWild PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfProgram")) (EApp (EApp (EApp (EVar "hasPreludeImpl") (EVar "e")) (EVar "method")) (EVar "key"))))
(DTypeSig false "hasPreludeImpl" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "hasPreludeImpl" ((PVar "e") (PVar "method") (PVar "key")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "preludeImplSym") (EVar "e")) (EVar "method")) (EVar "key"))))
(DTypeSig false "implGroupsForMethod" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ImplGroup")))))
(DFunDef false "implGroupsForMethod" ((PVar "e") (PVar "method")) (EApp (EApp (EVar "filterGroupsByMethod") (EVar "method")) (EUnOp "!" (EFieldAccess (EVar "e") "implGroups"))))
(DTypeSig true "implGroupsForMethodArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "ImplGroup")))))))
(DFunDef false "implGroupsForMethodArity" ((PVar "e") (PVar "method") (PVar "iface") (PVar "siteArity")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EVar "siteImpls") (EVar "e")) (EVar "method")) (EVar "iface")) (EVar "siteArity"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "filterGroupsForEntries") (EVar "e")) (EVar "method")) (EVar "entries")) (EApp (EApp (EVar "implGroupsForMethod") (EVar "e")) (EVar "method"))))))
(DTypeSig false "filterGroupsForEntries" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyApp (TyCon "List") (TyCon "ImplGroup")))))))
(DFunDef false "filterGroupsForEntries" ((PVar "e") (PVar "method") (PVar "entries") (PVar "groups")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "g") (PVar "rest"))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "entry")) (EBinOp "==" (EApp (EApp (EApp (EVar "implEntryFnName") (EVar "e")) (EVar "method")) (EVar "entry")) (EApp (EVar "groupFnName") (EVar "g"))))) (EVar "entries")) (EBinOp "::" (EVar "g") (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "groups"))))
(DTypeSig false "filterGroupsByMethod" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyApp (TyCon "List") (TyCon "ImplGroup")))))
(DFunDef false "filterGroupsByMethod" (PWild (PList)) (EListLit))
(DFunDef false "filterGroupsByMethod" ((PVar "method") (PCons (PVar "g") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "groupMethodOf") (EVar "g")) (EVar "method")) (EBinOp "::" (EVar "g") (EApp (EApp (EVar "filterGroupsByMethod") (EVar "method")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterGroupsByMethod") (EVar "method")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "groupTag" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "groupTag" ((PCon "ImplGroup" PWild (PVar "tag") PWild PWild PWild PWild PWild PWild)) (EVar "tag"))
(DTypeSig true "groupFnName" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "groupFnName" ((PCon "ImplGroup" PWild PWild PWild PWild PWild PWild PWild (PVar "fname"))) (EVar "fname"))
(DTypeSig true "groupInherits" (TyFun (TyCon "ImplGroup") (TyCon "Bool")))
(DFunDef false "groupInherits" ((PVar "g")) (EApp (EApp (EVar "startsWith") (EVar "defaultFnPrefix")) (EApp (EVar "groupFnName") (EVar "g"))))
(DTypeSig true "groupMethodOf" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "groupMethodOf" ((PCon "ImplGroup" (PVar "m") PWild PWild PWild PWild PWild PWild PWild)) (EVar "m"))
(DTypeSig true "groupPositionsOf" (TyFun (TyCon "ImplGroup") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "groupPositionsOf" ((PCon "ImplGroup" PWild PWild PWild PWild (PVar "p") PWild PWild PWild)) (EVar "p"))
(DTypeSig true "groupKey" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "groupKey" ((PCon "ImplGroup" PWild PWild (PVar "key") PWild PWild PWild PWild PWild)) (EVar "key"))
(DTypeSig true "groupClauses" (TyFun (TyCon "ImplGroup") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "groupClauses" ((PCon "ImplGroup" PWild PWild PWild PWild PWild PWild (PVar "clauses") PWild)) (EVar "clauses"))
(DTypeSig true "groupArity" (TyFun (TyCon "ImplGroup") (TyCon "Int")))
(DFunDef false "groupArity" ((PCon "ImplGroup" PWild PWild PWild PWild PWild (PVar "arity") PWild PWild)) (EVar "arity"))
(DTypeSig true "headGroup" (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyCon "ImplGroup")))
(DFunDef false "headGroup" ((PCons (PVar "g") PWild)) (EVar "g"))
(DFunDef false "headGroup" ((PList)) (EApp (EVar "panic") (ELit (LString "llvm: no impl group for arg-tag dispatch"))))
(DTypeSig true "headPos" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "headPos" ((PCons (PVar "p") PWild)) (EVar "p"))
(DFunDef false "headPos" ((PList)) (ELit (LInt 0)))
(DTypeSig true "implGroupScope" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "implGroupScope" ((PCon "ImplGroup" (PVar "method") PWild (PVar "key") PWild PWild PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "key")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString ""))))
(DTypeSig true "implGroupOrigin" (TyFun (TyCon "ImplGroup") (TyCon "SymbolOrigin")))
(DFunDef false "implGroupOrigin" ((PVar "g")) (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "groupMethodOf") (EVar "g")))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "groupTag") (EVar "g")))) (ELit (LString "")))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "indexImplGroupEntries" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyCon "CImplEntry"))))))
(DFunDef false "indexImplGroupEntries" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "indexImplGroupEntries" ((PCons (PVar "entry") (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "indexImplGroupEntries") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (EVar "entry")) (EVar "acc"))))
(DTypeSig true "resolveImplGroup" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CImplEntry")) (TyFun (TyCon "ImplClauseGroup") (TyCon "ImplGroup")))))
(DFunDef false "resolveImplGroup" ((PVar "e") (PVar "index") (PVar "group")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "llvm: invalid impl group ordinal"))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "i"))) (EVar "index"))))) (EFieldAccess (EVar "group") "indices"))) (DoExpr (EMatch (EVar "entries") (arm (PCons (PVar "ent") PWild) () (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (ETuple (EApp (EVar "implPats") (EVar "entry")) (EApp (EVar "entryBody") (EVar "entry"))))) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplGroup") (EFieldAccess (EVar "group") "method")) (EApp (EVar "entryTag") (EVar "ent"))) (EFieldAccess (EVar "group") "key")) (EApp (EVar "implEntrySymTag") (EVar "ent"))) (EApp (EVar "implEntryPositions") (EVar "ent"))) (EApp (EVar "clauseArity") (EVar "clauses"))) (EVar "clauses")) (EApp (EApp (EApp (EVar "implEntryFnName") (EVar "e")) (EFieldAccess (EVar "group") "method")) (EVar "ent")))))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "llvm: empty impl group"))))))))
(DTypeSig true "numberGroups" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ImplGroup"))))))
(DFunDef false "numberGroups" (PWild (PList)) (EListLit))
(DFunDef false "numberGroups" ((PVar "i") (PCons (PVar "g") (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EVar "intToString") (EVar "i")) (EVar "g")) (EApp (EApp (EVar "numberGroups") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_support") ((mem "implEntryDeclaredArity" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "clauseArity" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false) (mem "MethodImpls" true) (mem "emitHalfProgram" false) (mem "ImplGroup" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "entryTag" false) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "ImplSym" true) (mem "entryBody" false) (mem "entryIdentity" false) (mem "entryKey" false) (mem "entryMethod" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omMapValues" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "anyList" false) (mem "startsWith" false) (mem "dedupBy" false))))
(DTypeSig true "bareMethodDeclaredArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "bareMethodDeclaredArity" ((PVar "e") (PVar "method")) (EMatch (EFieldAccess (EApp (EApp (EVar "methodImpls") (EVar "e")) (EVar "method")) "inOrder") (arm (PCons (PVar "ent") PWild) () (EApp (EVar "implEntryDeclaredArity") (EVar "ent"))) (arm (PList) () (ELit (LInt 0)))))
(DTypeSig true "implEntryIfaceWord" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryIfaceWord" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild (PVar "iface") PWild PWild PWild PWild))) (EVar "iface"))
(DFunDef false "implEntryIfaceWord" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" (PVar "ifaceWord") PWild PWild PWild PWild PWild PWild))) (EVar "ifaceWord"))
(DTypeSig false "noMethodImpls" (TyCon "MethodImpls"))
(DFunDef false "noMethodImpls" () (ERecordCreate "MethodImpls" ((fa "inOrder" (EListLit)) (fa "byKey" (EVar "omEmpty")))))
(DTypeSig false "methodImplsOf" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "MethodImpls")))
(DFunDef false "methodImplsOf" ((PVar "newestFirst")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "dedupBy") (EVar "entryIdentity")) (EVar "newestFirst"))) (DoLet false true (PVar "keyed") (ELam ((PVar "ent")) (ETuple (EApp (EVar "entryKey") (EVar "ent")) (EVar "ent")))) (DoExpr (ERecordCreate "MethodImpls" ((fa "inOrder" (EApp (EVar "reverseL") (EVar "kept"))) (fa "byKey" (EApp (EVar "groupReversed") (EApp (EApp (EMethodRef "map") (EVar "keyed")) (EVar "kept")))))))))
(DTypeSig false "groupReversed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "groupReversed" ((PVar "pairs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "v") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "pairs")))
(DTypeSig true "installImplIndex" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Unit"))))
(DFunDef false "installImplIndex" ((PVar "e") (PVar "entries")) (EBlock (DoLet false false (PVar "newestFirst") (EApp (EVar "groupReversed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ent")) (ETuple (EApp (EVar "entryMethod") (EVar "ent")) (EVar "ent")))) (EVar "entries")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implsByMethod")) (EApp (EVar "Some") (EApp (EApp (EVar "omMapValues") (EVar "methodImplsOf")) (EVar "newestFirst")))))))
(DTypeSig false "methodImpls" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "MethodImpls"))))
(DFunDef false "methodImpls" ((PVar "e") (PVar "method")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "implsByMethod")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "optionOr") (EVar "noMethodImpls")) (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "m")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: implsByMethod read before install (internal error)"))))))
(DTypeSig false "narrowImplsByIface" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "narrowImplsByIface" ((PLit (LString "")) (PVar "impls")) (EVar "impls"))
(DFunDef false "narrowImplsByIface" ((PVar "iface") (PVar "impls")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ent")) (EBinOp "==" (EApp (EVar "implEntryIfaceWord") (EVar "ent")) (EVar "iface")))) (EVar "impls")))
(DTypeSig false "narrowImplsByArity" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "narrowImplsByArity" ((PVar "impls") (PVar "siteArity")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ent")) (EBinOp "==" (EApp (EVar "implEntryDeclaredArity") (EVar "ent")) (EVar "siteArity")))) (EVar "impls")))
(DTypeSig true "implForSite" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CImplEntry"))))))))
(DFunDef false "implForSite" ((PVar "e") (PVar "method") (PVar "iface") (PVar "tag") (PVar "siteArity")) (EBlock (DoLet false false (PVar "atKey") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "tag")) (EFieldAccess (EApp (EApp (EVar "methodImpls") (EVar "e")) (EVar "method")) "byKey")))) (DoExpr (EApp (EVar "head") (EApp (EApp (EVar "narrowImplsByArity") (EApp (EApp (EVar "narrowImplsByIface") (EVar "iface")) (EVar "atKey"))) (EVar "siteArity"))))))
(DTypeSig false "implDefaultFnName" (TyFun (TyCon "ImplSym") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implDefaultFnName" ((PCon "ImplSym" PWild (PVar "ifaceTag") (PVar "keyTag")) (PVar "method")) (EApp (EVar "LN.llvmName") (EApp (EApp (EApp (EVar "LN.LDefaultMethod") (EVar "ifaceTag")) (EVar "method")) (EVar "keyTag"))))
(DTypeSig false "defaultFnPrefix" (TyCon "String"))
(DFunDef false "defaultFnPrefix" () (ELit (LString "mdk.default.")))
(DTypeSig false "implFnName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implFnName" ((PVar "tag") (PVar "method")) (EApp (EVar "LN.llvmName") (EApp (EApp (EVar "LN.LImplMethod") (EVar "tag")) (EVar "method"))))
(DTypeSig true "preludeImplSymbols" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))
(DFunDef false "preludeImplSymbols" ((PVar "ownImpls") (PVar "entries")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EVar "implHeadRowKey") (EVar "row")))) (EVar "ownImpls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "preludeImplSymbolsGo") (EVar "own")) (EVar "entries")) (EVar "omEmpty")))))
(DTypeSig false "implHeadRowKey" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "implHeadRowKey" ((PTuple PWild PWild PWild (PVar "key"))) (EVar "key"))
(DTypeSig false "preludeImplSymbolsGo" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeImplSymbolsGo" (PWild (PList) PWild) (EListLit))
(DFunDef false "preludeImplSymbolsGo" ((PVar "own") (PCons (PVar "ent") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "method") (EApp (EVar "entryMethod") (EVar "ent"))) (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EVar "ent"))) (DoLet false false (PVar "implKey") (EApp (EApp (EVar "preludeImplPairKey") (EVar "method")) (EVar "key"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "implKey")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "preludeOwnsEntry") (EVar "own")) (EVar "ent")))) (EApp (EApp (EApp (EVar "preludeImplSymbolsGo") (EVar "own")) (EVar "rest")) (EVar "seen")) (EBinOp "::" (ETuple (EVar "method") (EVar "key") (EApp (EVar "implEntrySymTag") (EVar "ent"))) (EApp (EApp (EApp (EVar "preludeImplSymbolsGo") (EVar "own")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "implKey")) (ELit LUnit)) (EVar "seen"))))))))
(DTypeSig false "preludeOwnsEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CImplEntry") (TyCon "Bool"))))
(DFunDef false "preludeOwnsEntry" (PWild (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "preludeOwnsEntry" ((PVar "own") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild (PVar "key") PWild PWild PWild PWild))) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "own")))
(DTypeSig false "preludeImplPairKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "preludeImplPairKey" ((PVar "method") (PVar "identity")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "identity"))) (ELit (LString ""))))
(DTypeSig true "implEntryFnName" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyCon "String")))))
(DFunDef false "implEntryFnName" ((PVar "e") (PVar "method") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild (PCon "ImplSym" (PVar "tag") PWild PWild) PWild PWild PWild))) (EBlock (DoLet false false (PVar "byMethod") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "tag")) (EUnOp "!" (EFieldAccess (EVar "e") "implNames"))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "byMethod")) (arm (PCon "Some" (PVar "name")) () (EVar "name")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "implFnName") (EVar "tag")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implNames")) (EApp (EApp (EApp (EVar "omInsert") (EVar "tag")) (EApp (EApp (EApp (EVar "omInsert") (EVar "method")) (EVar "name")) (EVar "byMethod"))) (EUnOp "!" (EFieldAccess (EVar "e") "implNames"))))) (DoExpr (EVar "name"))))))))
(DFunDef false "implEntryFnName" ((PVar "e") (PVar "method") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild (PAs "sym" (PCon "ImplSym" PWild (PVar "iface") (PVar "key"))) PWild PWild PWild))) (EBlock (DoLet false false (PVar "byMethod") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EUnOp "!" (EFieldAccess (EVar "e") "defaultNames"))))) (DoLet false false (PVar "byKey") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "method")) (EVar "byMethod")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "byKey")) (arm (PCon "Some" (PVar "name")) () (EVar "name")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "implDefaultFnName") (EVar "sym")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "defaultNames")) (EApp (EApp (EApp (EVar "omInsert") (EVar "iface")) (EApp (EApp (EApp (EVar "omInsert") (EVar "method")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "name")) (EVar "byKey"))) (EVar "byMethod"))) (EUnOp "!" (EFieldAccess (EVar "e") "defaultNames"))))) (DoExpr (EVar "name"))))))))
(DTypeSig false "implEntrySymTag" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntrySymTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild (PCon "ImplSym" (PVar "tag") PWild PWild) PWild PWild PWild))) (EVar "tag"))
(DFunDef false "implEntrySymTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild (PCon "ImplSym" (PVar "tag") PWild PWild) PWild PWild PWild))) (EVar "tag"))
(DTypeSig false "preludeImplSym" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "preludeImplSym" ((PVar "e") (PVar "method") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "method")) (EFieldAccess (EFieldAccess (EVar "e") "input") "preludeImplIndex"))) (ELam ((PVar "byKey")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "byKey")))))
(DTypeSig false "taggedMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "taggedMethodNames" ((PVar "entries")) (EApp (EApp (EMethodRef "map") (EVar "entryMethod")) (EVar "entries")))
(DTypeSig true "installImplMethodSet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "Unit"))))
(DFunDef false "installImplMethodSet" ((PVar "e") (PVar "entries")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implMethodSet")) (EApp (EVar "Some") (EApp (EApp (EVar "omFromNames") (EApp (EVar "taggedMethodNames") (EVar "entries"))) (EVar "omEmpty")))))
(DTypeSig true "isImplMethod" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isImplMethod" ((PVar "e") (PVar "name")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "implMethodSet")) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "m"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: implMethodSet read before install (internal error)"))))))
(DTypeSig true "implPats" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "implPats" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") PWild))) (EVar "pats"))
(DFunDef false "implPats" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") PWild))) (EVar "pats"))
(DTypeSig false "implEntryPositions" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "implEntryPositions" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild (PVar "positions") PWild PWild))) (EVar "positions"))
(DFunDef false "implEntryPositions" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild (PVar "positions") PWild PWild))) (EVar "positions"))
(DTypeSig false "siteImpls" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CImplEntry")))))))
(DFunDef false "siteImpls" ((PVar "e") (PVar "name") (PVar "iface") (PVar "siteArity")) (EApp (EApp (EVar "narrowImplsByArity") (EApp (EApp (EVar "narrowImplsByIface") (EVar "iface")) (EFieldAccess (EApp (EApp (EVar "methodImpls") (EVar "e")) (EVar "name")) "inOrder"))) (EVar "siteArity")))
(DTypeSig true "foreignImplKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignImplKey" ((PVar "method") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))
(DTypeSig true "foreignImplGroup" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyCon "Bool"))))
(DFunDef false "foreignImplGroup" ((PVar "e") (PCon "ImplGroup" (PVar "method") PWild (PVar "key") PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "foreignImplKey") (EVar "method")) (EVar "key"))) (EFieldAccess (EVar "e") "foreignImpls")))
(DTypeSig true "hiddenImplGroup" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyCon "Bool"))))
(DFunDef false "hiddenImplGroup" ((PVar "e") (PCon "ImplGroup" (PVar "method") PWild (PVar "key") PWild PWild PWild PWild PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfProgram")) (EApp (EApp (EApp (EVar "hasPreludeImpl") (EVar "e")) (EVar "method")) (EVar "key"))))
(DTypeSig false "hasPreludeImpl" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "hasPreludeImpl" ((PVar "e") (PVar "method") (PVar "key")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "preludeImplSym") (EVar "e")) (EVar "method")) (EVar "key"))))
(DTypeSig false "implGroupsForMethod" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ImplGroup")))))
(DFunDef false "implGroupsForMethod" ((PVar "e") (PVar "method")) (EApp (EApp (EVar "filterGroupsByMethod") (EVar "method")) (EUnOp "!" (EFieldAccess (EVar "e") "implGroups"))))
(DTypeSig true "implGroupsForMethodArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "ImplGroup")))))))
(DFunDef false "implGroupsForMethodArity" ((PVar "e") (PVar "method") (PVar "iface") (PVar "siteArity")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EVar "siteImpls") (EVar "e")) (EVar "method")) (EVar "iface")) (EVar "siteArity"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "filterGroupsForEntries") (EVar "e")) (EVar "method")) (EVar "entries")) (EApp (EApp (EVar "implGroupsForMethod") (EVar "e")) (EVar "method"))))))
(DTypeSig false "filterGroupsForEntries" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyApp (TyCon "List") (TyCon "ImplGroup")))))))
(DFunDef false "filterGroupsForEntries" ((PVar "e") (PVar "method") (PVar "entries") (PVar "groups")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "g") (PVar "rest"))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "entry")) (EBinOp "==" (EApp (EApp (EApp (EVar "implEntryFnName") (EVar "e")) (EVar "method")) (EVar "entry")) (EApp (EVar "groupFnName") (EVar "g"))))) (EVar "entries")) (EBinOp "::" (EVar "g") (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "groups"))))
(DTypeSig false "filterGroupsByMethod" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyApp (TyCon "List") (TyCon "ImplGroup")))))
(DFunDef false "filterGroupsByMethod" (PWild (PList)) (EListLit))
(DFunDef false "filterGroupsByMethod" ((PVar "method") (PCons (PVar "g") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "groupMethodOf") (EVar "g")) (EVar "method")) (EBinOp "::" (EVar "g") (EApp (EApp (EVar "filterGroupsByMethod") (EVar "method")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterGroupsByMethod") (EVar "method")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "groupTag" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "groupTag" ((PCon "ImplGroup" PWild (PVar "tag") PWild PWild PWild PWild PWild PWild)) (EVar "tag"))
(DTypeSig true "groupFnName" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "groupFnName" ((PCon "ImplGroup" PWild PWild PWild PWild PWild PWild PWild (PVar "fname"))) (EVar "fname"))
(DTypeSig true "groupInherits" (TyFun (TyCon "ImplGroup") (TyCon "Bool")))
(DFunDef false "groupInherits" ((PVar "g")) (EApp (EApp (EVar "startsWith") (EVar "defaultFnPrefix")) (EApp (EVar "groupFnName") (EVar "g"))))
(DTypeSig true "groupMethodOf" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "groupMethodOf" ((PCon "ImplGroup" (PVar "m") PWild PWild PWild PWild PWild PWild PWild)) (EVar "m"))
(DTypeSig true "groupPositionsOf" (TyFun (TyCon "ImplGroup") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "groupPositionsOf" ((PCon "ImplGroup" PWild PWild PWild PWild (PVar "p") PWild PWild PWild)) (EVar "p"))
(DTypeSig true "groupKey" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "groupKey" ((PCon "ImplGroup" PWild PWild (PVar "key") PWild PWild PWild PWild PWild)) (EVar "key"))
(DTypeSig true "groupClauses" (TyFun (TyCon "ImplGroup") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "groupClauses" ((PCon "ImplGroup" PWild PWild PWild PWild PWild PWild (PVar "clauses") PWild)) (EVar "clauses"))
(DTypeSig true "groupArity" (TyFun (TyCon "ImplGroup") (TyCon "Int")))
(DFunDef false "groupArity" ((PCon "ImplGroup" PWild PWild PWild PWild PWild (PVar "arity") PWild PWild)) (EVar "arity"))
(DTypeSig true "headGroup" (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyCon "ImplGroup")))
(DFunDef false "headGroup" ((PCons (PVar "g") PWild)) (EVar "g"))
(DFunDef false "headGroup" ((PList)) (EApp (EVar "panic") (ELit (LString "llvm: no impl group for arg-tag dispatch"))))
(DTypeSig true "headPos" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "headPos" ((PCons (PVar "p") PWild)) (EVar "p"))
(DFunDef false "headPos" ((PList)) (ELit (LInt 0)))
(DTypeSig true "implGroupScope" (TyFun (TyCon "ImplGroup") (TyCon "String")))
(DFunDef false "implGroupScope" ((PCon "ImplGroup" (PVar "method") PWild (PVar "key") PWild PWild PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl.")) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "key")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "encodeComponent") (EVar "method")))) (ELit (LString ""))))
(DTypeSig true "implGroupOrigin" (TyFun (TyCon "ImplGroup") (TyCon "SymbolOrigin")))
(DFunDef false "implGroupOrigin" ((PVar "g")) (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "groupMethodOf") (EVar "g")))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "groupTag") (EVar "g")))) (ELit (LString "")))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "indexImplGroupEntries" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyCon "CImplEntry"))))))
(DFunDef false "indexImplGroupEntries" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "indexImplGroupEntries" ((PCons (PVar "entry") (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "indexImplGroupEntries") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (EVar "entry")) (EVar "acc"))))
(DTypeSig true "resolveImplGroup" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CImplEntry")) (TyFun (TyCon "ImplClauseGroup") (TyCon "ImplGroup")))))
(DFunDef false "resolveImplGroup" ((PVar "e") (PVar "index") (PVar "group")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "llvm: invalid impl group ordinal"))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "i"))) (EMethodRef "index"))))) (EFieldAccess (EVar "group") "indices"))) (DoExpr (EMatch (EVar "entries") (arm (PCons (PVar "ent") PWild) () (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (ETuple (EApp (EVar "implPats") (EVar "entry")) (EApp (EVar "entryBody") (EVar "entry"))))) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplGroup") (EFieldAccess (EVar "group") "method")) (EApp (EVar "entryTag") (EVar "ent"))) (EFieldAccess (EVar "group") "key")) (EApp (EVar "implEntrySymTag") (EVar "ent"))) (EApp (EVar "implEntryPositions") (EVar "ent"))) (EApp (EVar "clauseArity") (EVar "clauses"))) (EVar "clauses")) (EApp (EApp (EApp (EVar "implEntryFnName") (EVar "e")) (EFieldAccess (EVar "group") "method")) (EVar "ent")))))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "llvm: empty impl group"))))))))
(DTypeSig true "numberGroups" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ImplGroup")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ImplGroup"))))))
(DFunDef false "numberGroups" (PWild (PList)) (EListLit))
(DFunDef false "numberGroups" ((PVar "i") (PCons (PVar "g") (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EVar "intToString") (EVar "i")) (EVar "g")) (EApp (EApp (EVar "numberGroups") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
