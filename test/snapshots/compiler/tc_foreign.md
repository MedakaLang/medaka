# META
source_lines=436
stages=DESUGAR,MARK
# SOURCE
-- tc_foreign: extern signatures checked against the FFI-ABI crossable set and the FFI-ABI rules on
-- unlabelled and nullary externs, the checked heads of a foreign declaration for the emitters, and
-- the extern projections of a declaration list (`externDecls`, `directExternSigs`,
-- `declExternNames`).
--
-- Spec: FFI-ABI section 1 (the crossable set) and its preamble rules (T-FFI-UNLABELLED, -NULLARY);
-- EFFECTS section 2.3 (the `FFI` parameter grammar at a declaration).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_solve_givens`,
-- `tc_solve_entail`, `tc_solve`, `tc_solve_check`, `tc_shadow`, `tc_grants`, `tc_effects`,
-- `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`,
-- `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_types.{ForeignSymbol(..), GraphCtx, ModuleCtx}
import types.tc_diag.{pushTypeErrorAt}
import types.tc_decl_envs.{AliasTable}
import types.tc_decls_alias.{expandAliasHeadTy, expandAliasHeadTyWith}
import types.tc_env.{aliasTable}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  Decl(..),
  EffAtomTy(..),
  ExternBind(..),
  ExternDecl(..),
  externBindings,
  Loc(..),
  TabKey(..),
  Ty(..),
  firstTyLoc,
  isFixedIntHead,
  orElseLoc,
}
import types.ffi_bindings.{
  FfiDiag(..),
  ffiDeclarationDiags,
  ffiEarlyRowDiag,
  ffiNonCrossableMsg,
  ffiSymbolSignatureMsg,
}
import support.ordmap.{
  omHasKey,
  omInsert,
  omLookup,
  omSize,
  OrdMap,
}
import support.util.{
  allList,
  filterList,
  generatedExternSpelling,
}

-- The extern names of a declaration list, added to a name set.
export
addExternNames : List Decl -> OrdMap Unit -> OrdMap Unit
addExternNames ds names =
  fold (acc n => omInsert n () acc) names (declExternNames ds)

-- Apply the user-extern declaration rules unless the program under check is
-- stdlib-owned, OR the run has no builtin-extern catalog at all.
--
-- The second conjunct is not an ownership test — it is a "does this run know
-- what a foreign declaration IS" test.  `builtinExternNamesRef` is seeded ONLY by
-- `noteBuiltinExternNames`, inside `externSchemes … runtimeDecls`; the one call
-- site that builds the catalog passes `runtimeDecls` (138 rows), so for every
-- REAL entry point — `medaka check`/`build`/`test`/`lint`/`mcp`, the LSP, and
-- every graph driver — this map is non-empty and the guards fire exactly as before.
-- It is empty only when a compiler-internal one-module entry explicitly supplies no
-- runtime declarations, as `compiler/entries/typecheck_main.mdk` and
-- `compiler/entries/selfproc_tc_probe.mdk` do.  There a program writes the
-- catalog rows it needs itself (`extern Ref : a -> Ref a`), so no `extern` in it
-- is known to be a foreign declaration.
export
ffiStampMode : GraphCtx -> String -> Bool
ffiStampMode gctx mid =
  omSize gctx.builtinExternNamesRef.value > 0 && ffiStampModeOwned gctx mid

-- The ownership half, unchanged.  See `driveInputsFor` for why the two arms
-- read two different fields and why the default is "apply them".
ffiStampModeOwned : GraphCtx -> String -> Bool
-- `"__user__"` is the flat entry, not A LOADED MODULE, and this arm is what
-- actually fires on `medaka check <file>`.  The single-file front door does not
-- reach the `Flat` arm at all: `runCheck` → `checkOneToLinesWithRuntime` wraps the
-- program as the ONE-module graph `[("__user__", userProg)]`, the same synthetic id
-- ~10 drivers already use for "the single program under check".  Reading the flat
-- Bool here is exact rather than approximate — that id means "the entry", and the
-- Bool is the entry's ownership.  Dropping this clause turns
-- `medaka check stdlib/runtime.mdk` into a wall of declaration errors — the 132
-- catalog rows that do not name `FFI` would each fail the label rule.
ffiStampModeOwned gctx "__user__" = not gctx.config.value.tcFlatEntryIsStdlib
ffiStampModeOwned gctx mid = not (omHasKey mid gctx.config.value.tcStdlibOwned)

-- The row a full call of a user extern performs.  It is written on the last
-- arrow, and a row on an earlier one is refused (`ffiRowBeforeLastArrow`); the
-- atoms of every row on the spine are gathered all the same, so the other
-- rules judge such a declaration by all it wrote.
-- It is read as elaboration reads
-- it: each step of the arrow spine expands an alias at its head, so `type Eff r
-- = <FFI "c"> r; extern f : Int -> Eff Int` declares `<FFI "c">`, and `type CFn
-- = Int -> <> Int; extern g : CFn` declares an arrow (#3638).  An absent row is
-- `Some []`.  `None` = the signature has no arrow, so it has nowhere to carry a
-- row (`extern k : Int`), which the label rule refuses rather than passes.  A
-- constrained alias right-hand side unwraps like a constrained signature.
ffiDeclaredRow : ModuleCtx -> Ty -> Option (List EffAtomTy)
ffiDeclaredRow mctx t = match expandAliasHeadTy mctx t
  TyConstrained _ inner => ffiDeclaredRow mctx inner
  TyFun _ r => Some (ffiResultRow mctx r)
  _ => None

ffiResultRow : ModuleCtx -> Ty -> List EffAtomTy
ffiResultRow mctx t = match expandAliasHeadTy mctx t
  TyFun _ r => ffiResultRow mctx r
  TyEffect ls _ inner => ls ++ ffiResultRow mctx inner
  _ => []

-- ── the FFI-ABI.md §1 CROSSABLE SET ─────────────────────────────────────────
--
-- This is the single definition of "may this value cross the C boundary".
-- The lowering (#2074) consumes THIS predicate; it must not grow a second
-- notion of crossable in `compiler/backend/`, because the two would drift and
-- the drift is silent — an emitter that marshals a shape `check` rejected is
-- dead code, and one that marshals a shape `check` accepted but the emitter
-- does not know is a wrong-answer path.
--
-- The rows are `compiler/FFI-ABI.md` §1 verbatim: `Int`, `Float`, `Bool`,
-- `Char`, `String`, `Array Int`, `Unit`.  (`Unit` was added to §1/§2.6 on
-- 2026-08-27: it has NO runtime representation, so it crosses trivially — a
-- `Unit` parameter marshals to nothing and a `Unit` return is a C `void`.
-- Without it no void-returning C function, the commonest FFI shape, is
-- expressible at all.)  §1's closing sentence makes the set CLOSED
-- ("every other value kind … is explicitly not in the v1 crossable set"), so
-- this predicate is a whitelist, not a blacklist of §3's enumeration — a type
-- §3 forgot to name is still not crossable.
ffiCrossableTy : ModuleCtx -> Ty -> Bool
ffiCrossableTy mctx t = match expandAliasHeadTy mctx t
  TyCon { tyConName = n } => ffiCrossableConName n
  -- A named argument crosses as its type; the name is the authority the
  -- declared row charges, which is compile-time only.
  TyNamed _ inner _ => ffiCrossableTy mctx inner
  TyQual inner _ _ => ffiCrossableTy mctx inner
  -- `Array Int` and nothing else: §2.4 specifies only the all-immediate-element
  -- case, so `Array String` / `Array (Array Int)` fall through to False.
  TyApp a b => match (expandAliasHeadTy mctx a, expandAliasHeadTy mctx b)
    (TyCon { tyConName = "Array" }, TyCon { tyConName = "Int" }) => True
    _ => False
  _ => False

ffiCrossableConName : String -> Bool
ffiCrossableConName n =
  n == "Int"
    || n == "Float"
    || n == "Bool"
    || n == "Char"
    || n == "String"
    || n == "Unit"
    || isFixedIntHead n

-- Reject a user extern that names a non-crossable type (#2074, acceptance
-- bullet 2).  Gated on the SAME `ffiStampMode` Bool as the `<FFI>` stamp
-- itself: a signature the stamp does not touch is not a foreign declaration
-- this rule owns.  `stdlib/runtime.mdk`'s catalog and every compiler-internal
-- extern are therefore untouched, by construction rather than by a second
-- ownership test that could disagree with the first.
export
ffiCheckExternsCrossable : ModuleCtx -> Bool -> List Decl -> Unit
ffiCheckExternsCrossable _mctx False _ = ()
ffiCheckExternsCrossable mctx True ds = ffiCheckExternsGo mctx (externDecls ds)

ffiCheckExternsGo : ModuleCtx -> List Decl -> Unit
ffiCheckExternsGo _mctx [] = ()
ffiCheckExternsGo mctx ((DExtern (ExternDecl { edName = n, edTy = ty, ... })) :: rest) =
  if isNone (generatedExternSpelling n) then
    ffiCheckExternSig mctx n (firstTyLoc ty) ty
  ffiCheckExternsGo mctx rest
ffiCheckExternsGo mctx (_ :: rest) = ffiCheckExternsGo mctx rest

-- ── signature heads, for the emitter's FFI rows ─────────────────────────────
--
-- The `(argument heads, return head)` projection of a signature, the granularity
-- the checked FFI facts consumed by the emitter records for the emitter's FFI
-- index: a foreign call's representation is decided by its heads.  A type
-- variable projects to `_`, so renaming one changes nothing.  The projection
-- is not the crossable check, which reads the whole type (`ffiCheckExternSig`).
--
-- `expandAliasHeadTy` at each step for the reason `ffiCheckExternSig` needs it: an
-- alias-named arrow is invisible to a purely syntactic walk.  Cycles cannot recur
-- here: `rejectCyclicAliases` has emptied the table of them before the check seam.
ffiSigArgHeadsWith : AliasTable -> Ty -> List String
ffiSigArgHeadsWith aliases ty = match expandAliasHeadTyWith aliases ty
  TyConstrained _ inner => ffiSigArgHeadsWith aliases inner
  TyEffect _ _ inner => ffiSigArgHeadsWith aliases inner
  TyFun a r => ffiTyHeadNameWith aliases a :: ffiSigArgHeadsWith aliases r
  _ => []

ffiSigRetHeadWith : AliasTable -> Ty -> String
ffiSigRetHeadWith aliases ty = match expandAliasHeadTyWith aliases ty
  TyConstrained _ inner => ffiSigRetHeadWith aliases inner
  TyEffect _ _ inner => ffiSigRetHeadWith aliases inner
  TyFun _ r => ffiSigRetHeadWith aliases r
  t => ffiTyHeadNameWith aliases t

ffiTyHeadNameWith : AliasTable -> Ty -> String
ffiTyHeadNameWith aliases ty = match expandAliasHeadTyWith aliases ty
  TyCon { tyConName = n } => n
  TyApp a _ => ffiTyHeadNameWith aliases a
  TyVar _ => "_"
  TyConstrained _ t => ffiTyHeadNameWith aliases t
  TyEffect _ _ t => ffiTyHeadNameWith aliases t
  TyNamed _ t _ => ffiTyHeadNameWith aliases t
  TyQual t _ _ => ffiTyHeadNameWith aliases t
  -- A parenthesised arrow in a VALUE position (a function-typed parameter).  It
  -- gets its own token rather than falling into the catch-all so that two
  -- unrelated exotic shapes do not compare equal and re-open the exemption.
  TyFun _ _ => "->"
  _ => "?"

-- One row per extern a module declares: its host bindings and signature heads.
export
ffiExternTypeRowsWith : List (TabKey, (List String, Ty)) ->
  List Decl ->
  List (String, (List (String, String), (List String, String)))
ffiExternTypeRowsWith rows xs0 = go xs0
  where
    aliases = aliasTable rows
    go [] = []
    go ((DExtern d) :: rest) =
      (
          d.edName,
          (
            map (b => (b.ebHost, b.ebSymbol)) (externBindings d),
            (
              ffiSigArgHeadsWith aliases d.edTy,
              ffiSigRetHeadWith aliases d.edTy,
            ),
          ),
        )
        :: go rest
    go ((DAttrib _ inner) :: rest) = go (inner :: rest)
    go (_ :: rest) = go rest

-- Walk the arrow spine.  Every PARAM position and the final RESULT position is
-- a value that actually crosses; the row wrappers and the constraint prefix are
-- not values and are walked THROUGH, not checked.  `expandAliasHeadTy` at each
-- step for the same reason `ffiDeclaredRow` needs it: `type CFn = List Int -> <> Int`
-- hides the offending type behind a name a syntactic walk falls through.
-- `fb` is the WHOLE SIGNATURE's first located head, computed once at the decl and
-- used only when the offending position itself carries no location.  That case is
-- real, not theoretical: a bare `TyVar` has `firstTyLoc = None` (`ast.mdk`), so
-- `extern wrapL : a -> List a` reported its `a` parameter at `:1:0` — a caret on
-- line 1 of a file whose defect is on line 7, which ERROR-QUALITY §2.1 rules out.
-- `DExtern` has a `Loc` this diagnostic does not use (`edLoc`), so the
-- signature's own first `TyCon` is the nearest true anchor available.
ffiCheckExternSig : ModuleCtx -> String -> Option Loc -> Ty -> Unit
ffiCheckExternSig mctx n fb ty0 = go ty0
  where
    go ty = match expandAliasHeadTy mctx ty
      TyConstrained _ inner => go inner
      TyFun a r =>
        ffiCheckExternPos mctx n fb a
        go r
      TyEffect _ _ inner => go inner
      t => ffiCheckExternPos mctx n fb t

-- A VALUE position.  A function type landing here is the closure cell §3 rules
-- out, and it reaches this arm rather than `ffiCheckExternSig`'s `TyFun` arm
-- because a parenthesised arrow is an ARGUMENT, not the spine.
ffiCheckExternPos : ModuleCtx -> String -> Option Loc -> Ty -> Unit
ffiCheckExternPos mctx n fb t
  | ffiCrossableTy mctx t = ()
  | otherwise =
    pushTypeErrorAt
      mctx
      TFfiNoncrossable
      (orElseLoc (firstTyLoc t) fb)
      (ffiNonCrossableMsg n t)

-- ── the DECLARED-ROW HONESTY rule (F1, epic #2070) ──────────────────────────
--
-- The row a reader sees in the source and the row the effect system enforces
-- must be the same object, so a user extern's terminal row is never rewritten:
-- the author writes `FFI`, or the declaration fails.  This holds for every row
-- shape, not just the empty one: `<Net "a.com/*">` is rejected rather than
-- silently widened to `<FFI, Net "a.com/*">`.
--
-- Every user `extern` is a foreign call by construction (`compiler/FFI-ABI.md`;
-- nothing in the language distinguishes "models a real foreign symbol" from "is
-- effect-domain test furniture"), so there is no carve-out for a row that names
-- some other domain — `<Net "a.com/*">` must be written `<FFI, Net "a.com/*">`.
--
-- Gated on the same `ffiStampMode` Bool as the crossable guard.
export
ffiCheckExternsLabelled : ModuleCtx -> Bool -> List Decl -> Unit
ffiCheckExternsLabelled _mctx False _ = ()
ffiCheckExternsLabelled mctx True ds = ffiCheckLabelsGo mctx (externDecls ds)

ffiCheckLabelsGo : ModuleCtx -> List Decl -> Unit
ffiCheckLabelsGo _mctx [] = ()
ffiCheckLabelsGo mctx ((DExtern d) :: rest) =
  if ffiRowBeforeLastArrow mctx d.edTy then pushFfiDiag mctx (ffiEarlyRowDiag d)
  each (pushFfiDiag mctx) (ffiDeclarationDiags d (ffiDeclaredRow mctx d.edTy))
  ffiCheckLabelsGo mctx rest
ffiCheckLabelsGo mctx (_ :: rest) = ffiCheckLabelsGo mctx rest

-- Whether an arrow before the last of the spine of [t] carries a row.  The
-- foreign function is called when its last argument is given.  A row on an
-- earlier arrow would be performed by a partial application, which calls
-- nothing, and the application that makes the call would perform no row.
ffiRowBeforeLastArrow : ModuleCtx -> Ty -> Bool
ffiRowBeforeLastArrow mctx t = match expandAliasHeadTy mctx t
  TyConstrained _ inner => ffiRowBeforeLastArrow mctx inner
  TyFun _ r => match expandAliasHeadTy mctx r
    TyEffect atoms tails inner => match expandAliasHeadTy mctx inner
      TyFun _ _ =>
        not (isEmpty atoms)
          || not (isEmpty tails)
          || ffiRowBeforeLastArrow mctx inner
      _ => False
    later => ffiRowBeforeLastArrow mctx later
  _ => False

-- One C symbol is one C function, so every extern of the program that binds it
-- declares one signature, compared by the heads the marshalling reads.  The first
-- checked owns the symbol, and a later one that differs is refused at its binding.
-- Gated on the same `ffiStampMode` Bool as the other two rules.
export
ffiCheckExternSymbols : ModuleCtx -> Bool -> List Decl -> Unit
ffiCheckExternSymbols _mctx False _ = ()
ffiCheckExternSymbols mctx True ds =
  each
    (bindForeignSymbol mctx)
    (foreignSymbolsOf
      mctx.mcCells.aliasTableRef.value
      mctx.mcCells.currentModuleRef.value
      ds)

-- The C symbols the externs of module [mid] bind, in declaration order, each with
-- its binding's place and its signature read through [aliases].
export
foreignSymbolsOf : AliasTable ->
  String ->
  List Decl ->
  List (ExternBind, ForeignSymbol)
foreignSymbolsOf aliases mid decls = flatMap symbolsIn decls
  where
    symbolsIn (DAttrib _ d) = symbolsIn d
    symbolsIn (DExtern d) =
      map
        (b => (
          b,
          ForeignSymbol {
            fsExtern = d.edName,
            fsModule = mid,
            fsHeads = (
              ffiSigArgHeadsWith aliases d.edTy,
              ffiSigRetHeadWith aliases d.edTy,
            ),
          },
        ))
        (filterList (b => b.ebHost == "c") (externBindings d))
    symbolsIn _ = []

-- The owner of [b]'s symbol among [gctx]'s modules so far, when it declares another
-- signature than [sym].
symbolRival : GraphCtx -> (ExternBind, ForeignSymbol) -> Option ForeignSymbol
symbolRival gctx (b, sym) =
  match omLookup b.ebSymbol gctx.crossRun.foreignSymbolsRef.value
    Some first if first.fsHeads /= sym.fsHeads => Some first
    _ => None

-- Makes [sym] the owner of [b]'s symbol, unless it has one.
claimSymbol : GraphCtx -> (ExternBind, ForeignSymbol) -> Unit
claimSymbol gctx (b, sym) =
  let owners = gctx.crossRun.foreignSymbolsRef.value
  if not (omHasKey b.ebSymbol owners) then
    gctx.crossRun.foreignSymbolsRef := omInsert b.ebSymbol sym owners

-- Claims each of [syms], or none of them when one's symbol has an owner that
-- declares another signature; the answer is whether they were claimed.
export
claimSymbols : GraphCtx -> List (ExternBind, ForeignSymbol) -> Bool
claimSymbols gctx syms =
  let free = allList (s => isNone (symbolRival gctx s)) syms
  if free then each (claimSymbol gctx) syms
  free

bindForeignSymbol : ModuleCtx -> (ExternBind, ForeignSymbol) -> Unit
bindForeignSymbol mctx (b, sym) = match symbolRival mctx.mcGraph (b, sym)
  None => claimSymbol mctx.mcGraph (b, sym)
  Some first =>
    let owner =
      if first.fsModule == sym.fsModule then None else Some first.fsModule
    pushTypeErrorAt
      mctx
      TFfiSymbolSignature
      (Some b.ebLoc)
      (ffiSymbolSignatureMsg
        (sym.fsExtern, sym.fsHeads)
        b.ebSymbol
        (first.fsExtern, first.fsHeads)
        owner)

pushFfiDiag : ModuleCtx -> FfiDiag -> Unit
pushFfiDiag mctx (FfiDiag code loc msg) = pushTypeErrorAt mctx code loc msg

-- The `DExtern` sublist, in order.  Its own clause rather than a `filter` with a
-- lambda predicate: `Decl` has no cheap "is an extern" projection, so the pattern
-- match IS the predicate.
export
externDecls : List Decl -> List Decl
externDecls [] = []
externDecls ((d@(DExtern _)) :: rest) = d :: externDecls rest
externDecls (_ :: rest) = externDecls rest

-- The `DExtern`s of `ds` that do not declare a runtime-generated name
-- (`generatedExternSpelling`).  Such a declaration is refused by
-- `ffiDeclarationDiags`, and seeds no scheme, so the catalog's own entry for
-- the name stays the one every use is typed against.
export
nonGeneratedExternDecls : List Decl -> List Decl
nonGeneratedExternDecls [] = []
nonGeneratedExternDecls ((DExtern (ExternDecl { edName = n, ... })) :: rest)
  | isSome (generatedExternSpelling n) = nonGeneratedExternDecls rest
nonGeneratedExternDecls (d :: rest) = d :: nonGeneratedExternDecls rest

export
directExternSigs : List Decl -> List (String, Ty)
directExternSigs [] = []
directExternSigs ((DExtern (ExternDecl { edName = n, edTy = ty, ... })) :: rest) =
  (n, ty) :: directExternSigs rest
directExternSigs (_ :: rest) = directExternSigs rest

export
declExternNames : List Decl -> List String
declExternNames decls = map fst (directExternSigs decls)
# DESUGAR
(DUse false (UseGroup ("types" "tc_types") ((mem "ForeignSymbol" true) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorAt" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasTable" false))))
(DUse false (UseGroup ("types" "tc_decls_alias") ((mem "expandAliasHeadTy" false) (mem "expandAliasHeadTyWith" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasTable" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "ExternBind" true) (mem "ExternDecl" true) (mem "externBindings" false) (mem "Loc" true) (mem "TabKey" true) (mem "Ty" true) (mem "firstTyLoc" false) (mem "isFixedIntHead" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "ffi_bindings") ((mem "FfiDiag" true) (mem "ffiDeclarationDiags" false) (mem "ffiEarlyRowDiag" false) (mem "ffiNonCrossableMsg" false) (mem "ffiSymbolSignatureMsg" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "filterList" false) (mem "generatedExternSpelling" false))))
(DTypeSig true "addExternNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "addExternNames" ((PVar "ds") (PVar "names")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")))) (EVar "names")) (EApp (EVar "declExternNames") (EVar "ds"))))
(DTypeSig true "ffiStampMode" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ffiStampMode" ((PVar "gctx") (PVar "mid")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EVar "gctx") "builtinExternNamesRef") "value")) (ELit (LInt 0))) (EApp (EApp (EVar "ffiStampModeOwned") (EVar "gctx")) (EVar "mid"))))
(DTypeSig false "ffiStampModeOwned" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ffiStampModeOwned" ((PVar "gctx") (PLit (LString "__user__"))) (EApp (EVar "not") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcFlatEntryIsStdlib")))
(DFunDef false "ffiStampModeOwned" ((PVar "gctx") (PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcStdlibOwned"))))
(DTypeSig false "ffiDeclaredRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))))
(DFunDef false "ffiDeclaredRow" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EApp (EVar "ffiDeclaredRow") (EVar "mctx")) (EVar "inner"))) (arm (PCon "TyFun" PWild (PVar "r")) () (EApp (EVar "Some") (EApp (EApp (EVar "ffiResultRow") (EVar "mctx")) (EVar "r")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ffiResultRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))
(DFunDef false "ffiResultRow" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PCon "TyFun" PWild (PVar "r")) () (EApp (EApp (EVar "ffiResultRow") (EVar "mctx")) (EVar "r"))) (arm (PCon "TyEffect" (PVar "ls") PWild (PVar "inner")) () (EBinOp "++" (EVar "ls") (EApp (EApp (EVar "ffiResultRow") (EVar "mctx")) (EVar "inner")))) (arm PWild () (EListLit))))
(DTypeSig false "ffiCrossableTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "ffiCrossableTy" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PRec "TyCon" ((rf "tyConName" (PVar "n"))) false) () (EApp (EVar "ffiCrossableConName") (EVar "n"))) (arm (PCon "TyNamed" PWild (PVar "inner") PWild) () (EApp (EApp (EVar "ffiCrossableTy") (EVar "mctx")) (EVar "inner"))) (arm (PCon "TyQual" (PVar "inner") PWild PWild) () (EApp (EApp (EVar "ffiCrossableTy") (EVar "mctx")) (EVar "inner"))) (arm (PCon "TyApp" (PVar "a") (PVar "b")) () (EMatch (ETuple (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PLit (LString "Array")))) false) (PRec "TyCon" ((rf "tyConName" (PLit (LString "Int")))) false)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "ffiCrossableConName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "ffiCrossableConName" ((PVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LString "Int"))) (EBinOp "==" (EVar "n") (ELit (LString "Float")))) (EBinOp "==" (EVar "n") (ELit (LString "Bool")))) (EBinOp "==" (EVar "n") (ELit (LString "Char")))) (EBinOp "==" (EVar "n") (ELit (LString "String")))) (EBinOp "==" (EVar "n") (ELit (LString "Unit")))) (EApp (EVar "isFixedIntHead") (EVar "n"))))
(DTypeSig true "ffiCheckExternsCrossable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "ffiCheckExternsCrossable" ((PVar "_mctx") (PCon "False") PWild) (ELit LUnit))
(DFunDef false "ffiCheckExternsCrossable" ((PVar "mctx") (PCon "True") (PVar "ds")) (EApp (EApp (EVar "ffiCheckExternsGo") (EVar "mctx")) (EApp (EVar "externDecls") (EVar "ds"))))
(DTypeSig false "ffiCheckExternsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "ffiCheckExternsGo" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "ffiCheckExternsGo" ((PVar "mctx") (PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n")) (rf "edTy" (PVar "ty"))) true)) (PVar "rest"))) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EApp (EVar "generatedExternSpelling") (EVar "n"))) (EApp (EApp (EApp (EApp (EVar "ffiCheckExternSig") (EVar "mctx")) (EVar "n")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EVar "ty")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "ffiCheckExternsGo") (EVar "mctx")) (EVar "rest")))))
(DFunDef false "ffiCheckExternsGo" ((PVar "mctx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "ffiCheckExternsGo") (EVar "mctx")) (EVar "rest")))
(DTypeSig false "ffiSigArgHeadsWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ffiSigArgHeadsWith" ((PVar "aliases") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTyWith") (EVar "aliases")) (EVar "ty")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EVar "inner"))) (arm (PCon "TyEffect" PWild PWild (PVar "inner")) () (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EVar "inner"))) (arm (PCon "TyFun" (PVar "a") (PVar "r")) () (EBinOp "::" (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "a")) (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EVar "r")))) (arm PWild () (EListLit))))
(DTypeSig false "ffiSigRetHeadWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ffiSigRetHeadWith" ((PVar "aliases") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTyWith") (EVar "aliases")) (EVar "ty")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EVar "inner"))) (arm (PCon "TyEffect" PWild PWild (PVar "inner")) () (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EVar "inner"))) (arm (PCon "TyFun" PWild (PVar "r")) () (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EVar "r"))) (arm (PVar "t") () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t")))))
(DTypeSig false "ffiTyHeadNameWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ffiTyHeadNameWith" ((PVar "aliases") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTyWith") (EVar "aliases")) (EVar "ty")) (arm (PRec "TyCon" ((rf "tyConName" (PVar "n"))) false) () (EVar "n")) (arm (PCon "TyApp" (PVar "a") PWild) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "a"))) (arm (PCon "TyVar" PWild) () (ELit (LString "_"))) (arm (PCon "TyConstrained" PWild (PVar "t")) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t"))) (arm (PCon "TyEffect" PWild PWild (PVar "t")) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t"))) (arm (PCon "TyNamed" PWild (PVar "t") PWild) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t"))) (arm (PCon "TyQual" (PVar "t") PWild PWild) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t"))) (arm (PCon "TyFun" PWild PWild) () (ELit (LString "->"))) (arm PWild () (ELit (LString "?")))))
(DTypeSig true "ffiExternTypeRowsWith" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "ffiExternTypeRowsWith" ((PVar "rows") (PVar "xs0")) (ELetGroup ((lgb "aliases" (clause () (EApp (EVar "aliasTable") (EVar "rows")))) (lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DExtern" (PVar "d")) (PVar "rest"))) (EBinOp "::" (ETuple (EFieldAccess (EVar "d") "edName") (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EFieldAccess (EVar "b") "ebHost") (EFieldAccess (EVar "b") "ebSymbol")))) (EApp (EVar "externBindings") (EVar "d"))) (ETuple (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EFieldAccess (EVar "d") "edTy")) (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EFieldAccess (EVar "d") "edTy"))))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "inner") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ffiCheckExternSig" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "ffiCheckExternSig" ((PVar "mctx") (PVar "n") (PVar "fb") (PVar "ty0")) (ELetGroup ((lgb "go" (clause ((PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "ty")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EVar "go") (EVar "inner"))) (arm (PCon "TyFun" (PVar "a") (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "ffiCheckExternPos") (EVar "mctx")) (EVar "n")) (EVar "fb")) (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "r"))))) (arm (PCon "TyEffect" PWild PWild (PVar "inner")) () (EApp (EVar "go") (EVar "inner"))) (arm (PVar "t") () (EApp (EApp (EApp (EApp (EVar "ffiCheckExternPos") (EVar "mctx")) (EVar "n")) (EVar "fb")) (EVar "t"))))))) (EApp (EVar "go") (EVar "ty0"))))
(DTypeSig false "ffiCheckExternPos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "ffiCheckExternPos" ((PVar "mctx") (PVar "n") (PVar "fb") (PVar "t")) (EIf (EApp (EApp (EVar "ffiCrossableTy") (EVar "mctx")) (EVar "t")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TFfiNoncrossable")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "fb"))) (EApp (EApp (EVar "ffiNonCrossableMsg") (EVar "n")) (EVar "t"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ffiCheckExternsLabelled" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "ffiCheckExternsLabelled" ((PVar "_mctx") (PCon "False") PWild) (ELit LUnit))
(DFunDef false "ffiCheckExternsLabelled" ((PVar "mctx") (PCon "True") (PVar "ds")) (EApp (EApp (EVar "ffiCheckLabelsGo") (EVar "mctx")) (EApp (EVar "externDecls") (EVar "ds"))))
(DTypeSig false "ffiCheckLabelsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "ffiCheckLabelsGo" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "ffiCheckLabelsGo" ((PVar "mctx") (PCons (PCon "DExtern" (PVar "d")) (PVar "rest"))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "ffiRowBeforeLastArrow") (EVar "mctx")) (EFieldAccess (EVar "d") "edTy")) (EApp (EApp (EVar "pushFfiDiag") (EVar "mctx")) (EApp (EVar "ffiEarlyRowDiag") (EVar "d"))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "pushFfiDiag") (EVar "mctx"))) (EApp (EApp (EVar "ffiDeclarationDiags") (EVar "d")) (EApp (EApp (EVar "ffiDeclaredRow") (EVar "mctx")) (EFieldAccess (EVar "d") "edTy"))))) (DoExpr (EApp (EApp (EVar "ffiCheckLabelsGo") (EVar "mctx")) (EVar "rest")))))
(DFunDef false "ffiCheckLabelsGo" ((PVar "mctx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "ffiCheckLabelsGo") (EVar "mctx")) (EVar "rest")))
(DTypeSig false "ffiRowBeforeLastArrow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "ffiRowBeforeLastArrow" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EApp (EVar "ffiRowBeforeLastArrow") (EVar "mctx")) (EVar "inner"))) (arm (PCon "TyFun" PWild (PVar "r")) () (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "r")) (arm (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "inner")) () (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "inner")) (arm (PCon "TyFun" PWild PWild) () (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "atoms"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "tails")))) (EApp (EApp (EVar "ffiRowBeforeLastArrow") (EVar "mctx")) (EVar "inner")))) (arm PWild () (EVar "False")))) (arm (PVar "later") () (EApp (EApp (EVar "ffiRowBeforeLastArrow") (EVar "mctx")) (EVar "later"))))) (arm PWild () (EVar "False"))))
(DTypeSig true "ffiCheckExternSymbols" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "ffiCheckExternSymbols" ((PVar "_mctx") (PCon "False") PWild) (ELit LUnit))
(DFunDef false "ffiCheckExternSymbols" ((PVar "mctx") (PCon "True") (PVar "ds")) (EApp (EApp (EVar "each") (EApp (EVar "bindForeignSymbol") (EVar "mctx"))) (EApp (EApp (EApp (EVar "foreignSymbolsOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "ds"))))
(DTypeSig true "foreignSymbolsOf" (TyFun (TyCon "AliasTable") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol")))))))
(DFunDef false "foreignSymbolsOf" ((PVar "aliases") (PVar "mid") (PVar "decls")) (ELetGroup ((lgb "symbolsIn" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "symbolsIn") (EVar "d"))) (clause ((PCon "DExtern" (PVar "d"))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "b") (ERecordCreate "ForeignSymbol" ((fa "fsExtern" (EFieldAccess (EVar "d") "edName")) (fa "fsModule" (EVar "mid")) (fa "fsHeads" (ETuple (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EFieldAccess (EVar "d") "edTy")) (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EFieldAccess (EVar "d") "edTy"))))))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "ebHost") (ELit (LString "c"))))) (EApp (EVar "externBindings") (EVar "d"))))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "flatMap") (EVar "symbolsIn")) (EVar "decls"))))
(DTypeSig false "symbolRival" (TyFun (TyCon "GraphCtx") (TyFun (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol")) (TyApp (TyCon "Option") (TyCon "ForeignSymbol")))))
(DFunDef false "symbolRival" ((PVar "gctx") (PTuple (PVar "b") (PVar "sym"))) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ebSymbol")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "foreignSymbolsRef") "value")) (arm (PCon "Some" (PVar "first")) ((GBool (EBinOp "/=" (EFieldAccess (EVar "first") "fsHeads") (EFieldAccess (EVar "sym") "fsHeads")))) (EApp (EVar "Some") (EVar "first"))) (arm PWild () (EVar "None"))))
(DTypeSig false "claimSymbol" (TyFun (TyCon "GraphCtx") (TyFun (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol")) (TyCon "Unit"))))
(DFunDef false "claimSymbol" ((PVar "gctx") (PTuple (PVar "b") (PVar "sym"))) (EBlock (DoLet false false (PVar "owners") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "foreignSymbolsRef") "value")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "b") "ebSymbol")) (EVar "owners"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "foreignSymbolsRef")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ebSymbol")) (EVar "sym")) (EVar "owners"))) (ELit LUnit)))))
(DTypeSig true "claimSymbols" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol"))) (TyCon "Bool"))))
(DFunDef false "claimSymbols" ((PVar "gctx") (PVar "syms")) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "allList") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EApp (EVar "symbolRival") (EVar "gctx")) (EVar "s"))))) (EVar "syms"))) (DoExpr (EIf (EVar "free") (EApp (EApp (EVar "each") (EApp (EVar "claimSymbol") (EVar "gctx"))) (EVar "syms")) (ELit LUnit))) (DoExpr (EVar "free"))))
(DTypeSig false "bindForeignSymbol" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol")) (TyCon "Unit"))))
(DFunDef false "bindForeignSymbol" ((PVar "mctx") (PTuple (PVar "b") (PVar "sym"))) (EMatch (EApp (EApp (EVar "symbolRival") (EFieldAccess (EVar "mctx") "mcGraph")) (ETuple (EVar "b") (EVar "sym"))) (arm (PCon "None") () (EApp (EApp (EVar "claimSymbol") (EFieldAccess (EVar "mctx") "mcGraph")) (ETuple (EVar "b") (EVar "sym")))) (arm (PCon "Some" (PVar "first")) () (EBlock (DoLet false false (PVar "owner") (EIf (EBinOp "==" (EFieldAccess (EVar "first") "fsModule") (EFieldAccess (EVar "sym") "fsModule")) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "first") "fsModule")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TFfiSymbolSignature")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EApp (EApp (EVar "ffiSymbolSignatureMsg") (ETuple (EFieldAccess (EVar "sym") "fsExtern") (EFieldAccess (EVar "sym") "fsHeads"))) (EFieldAccess (EVar "b") "ebSymbol")) (ETuple (EFieldAccess (EVar "first") "fsExtern") (EFieldAccess (EVar "first") "fsHeads"))) (EVar "owner"))))))))
(DTypeSig false "pushFfiDiag" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "FfiDiag") (TyCon "Unit"))))
(DFunDef false "pushFfiDiag" ((PVar "mctx") (PCon "FfiDiag" (PVar "code") (PVar "loc") (PVar "msg"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "msg")))
(DTypeSig true "externDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "externDecls" ((PList)) (EListLit))
(DFunDef false "externDecls" ((PCons (PAs "d" (PCon "DExtern" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "d") (EApp (EVar "externDecls") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDecls") (EVar "rest")))
(DTypeSig true "nonGeneratedExternDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "nonGeneratedExternDecls" ((PList)) (EListLit))
(DFunDef false "nonGeneratedExternDecls" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EVar "generatedExternSpelling") (EVar "n"))) (EApp (EVar "nonGeneratedExternDecls") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "nonGeneratedExternDecls" ((PCons (PVar "d") (PVar "rest"))) (EBinOp "::" (EVar "d") (EApp (EVar "nonGeneratedExternDecls") (EVar "rest"))))
(DTypeSig true "directExternSigs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "directExternSigs" ((PList)) (EListLit))
(DFunDef false "directExternSigs" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n")) (rf "edTy" (PVar "ty"))) true)) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EVar "ty")) (EApp (EVar "directExternSigs") (EVar "rest"))))
(DFunDef false "directExternSigs" ((PCons PWild (PVar "rest"))) (EApp (EVar "directExternSigs") (EVar "rest")))
(DTypeSig true "declExternNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declExternNames" ((PVar "decls")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "directExternSigs") (EVar "decls"))))
# MARK
(DUse false (UseGroup ("types" "tc_types") ((mem "ForeignSymbol" true) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorAt" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasTable" false))))
(DUse false (UseGroup ("types" "tc_decls_alias") ((mem "expandAliasHeadTy" false) (mem "expandAliasHeadTyWith" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasTable" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "ExternBind" true) (mem "ExternDecl" true) (mem "externBindings" false) (mem "Loc" true) (mem "TabKey" true) (mem "Ty" true) (mem "firstTyLoc" false) (mem "isFixedIntHead" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "ffi_bindings") ((mem "FfiDiag" true) (mem "ffiDeclarationDiags" false) (mem "ffiEarlyRowDiag" false) (mem "ffiNonCrossableMsg" false) (mem "ffiSymbolSignatureMsg" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "filterList" false) (mem "generatedExternSpelling" false))))
(DTypeSig true "addExternNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "addExternNames" ((PVar "ds") (PVar "names")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")))) (EVar "names")) (EApp (EVar "declExternNames") (EVar "ds"))))
(DTypeSig true "ffiStampMode" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ffiStampMode" ((PVar "gctx") (PVar "mid")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EVar "gctx") "builtinExternNamesRef") "value")) (ELit (LInt 0))) (EApp (EApp (EVar "ffiStampModeOwned") (EVar "gctx")) (EVar "mid"))))
(DTypeSig false "ffiStampModeOwned" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ffiStampModeOwned" ((PVar "gctx") (PLit (LString "__user__"))) (EApp (EVar "not") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcFlatEntryIsStdlib")))
(DFunDef false "ffiStampModeOwned" ((PVar "gctx") (PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcStdlibOwned"))))
(DTypeSig false "ffiDeclaredRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))))
(DFunDef false "ffiDeclaredRow" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EApp (EVar "ffiDeclaredRow") (EVar "mctx")) (EVar "inner"))) (arm (PCon "TyFun" PWild (PVar "r")) () (EApp (EVar "Some") (EApp (EApp (EVar "ffiResultRow") (EVar "mctx")) (EVar "r")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ffiResultRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))
(DFunDef false "ffiResultRow" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PCon "TyFun" PWild (PVar "r")) () (EApp (EApp (EVar "ffiResultRow") (EVar "mctx")) (EVar "r"))) (arm (PCon "TyEffect" (PVar "ls") PWild (PVar "inner")) () (EBinOp "++" (EVar "ls") (EApp (EApp (EVar "ffiResultRow") (EVar "mctx")) (EVar "inner")))) (arm PWild () (EListLit))))
(DTypeSig false "ffiCrossableTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "ffiCrossableTy" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PRec "TyCon" ((rf "tyConName" (PVar "n"))) false) () (EApp (EVar "ffiCrossableConName") (EVar "n"))) (arm (PCon "TyNamed" PWild (PVar "inner") PWild) () (EApp (EApp (EVar "ffiCrossableTy") (EVar "mctx")) (EVar "inner"))) (arm (PCon "TyQual" (PVar "inner") PWild PWild) () (EApp (EApp (EVar "ffiCrossableTy") (EVar "mctx")) (EVar "inner"))) (arm (PCon "TyApp" (PVar "a") (PVar "b")) () (EMatch (ETuple (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PLit (LString "Array")))) false) (PRec "TyCon" ((rf "tyConName" (PLit (LString "Int")))) false)) () (EVar "True")) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "ffiCrossableConName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "ffiCrossableConName" ((PVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LString "Int"))) (EBinOp "==" (EVar "n") (ELit (LString "Float")))) (EBinOp "==" (EVar "n") (ELit (LString "Bool")))) (EBinOp "==" (EVar "n") (ELit (LString "Char")))) (EBinOp "==" (EVar "n") (ELit (LString "String")))) (EBinOp "==" (EVar "n") (ELit (LString "Unit")))) (EApp (EVar "isFixedIntHead") (EVar "n"))))
(DTypeSig true "ffiCheckExternsCrossable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "ffiCheckExternsCrossable" ((PVar "_mctx") (PCon "False") PWild) (ELit LUnit))
(DFunDef false "ffiCheckExternsCrossable" ((PVar "mctx") (PCon "True") (PVar "ds")) (EApp (EApp (EVar "ffiCheckExternsGo") (EVar "mctx")) (EApp (EVar "externDecls") (EVar "ds"))))
(DTypeSig false "ffiCheckExternsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "ffiCheckExternsGo" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "ffiCheckExternsGo" ((PVar "mctx") (PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n")) (rf "edTy" (PVar "ty"))) true)) (PVar "rest"))) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EApp (EVar "generatedExternSpelling") (EVar "n"))) (EApp (EApp (EApp (EApp (EVar "ffiCheckExternSig") (EVar "mctx")) (EVar "n")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EVar "ty")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "ffiCheckExternsGo") (EVar "mctx")) (EVar "rest")))))
(DFunDef false "ffiCheckExternsGo" ((PVar "mctx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "ffiCheckExternsGo") (EVar "mctx")) (EVar "rest")))
(DTypeSig false "ffiSigArgHeadsWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ffiSigArgHeadsWith" ((PVar "aliases") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTyWith") (EVar "aliases")) (EVar "ty")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EVar "inner"))) (arm (PCon "TyEffect" PWild PWild (PVar "inner")) () (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EVar "inner"))) (arm (PCon "TyFun" (PVar "a") (PVar "r")) () (EBinOp "::" (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "a")) (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EVar "r")))) (arm PWild () (EListLit))))
(DTypeSig false "ffiSigRetHeadWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ffiSigRetHeadWith" ((PVar "aliases") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTyWith") (EVar "aliases")) (EVar "ty")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EVar "inner"))) (arm (PCon "TyEffect" PWild PWild (PVar "inner")) () (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EVar "inner"))) (arm (PCon "TyFun" PWild (PVar "r")) () (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EVar "r"))) (arm (PVar "t") () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t")))))
(DTypeSig false "ffiTyHeadNameWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "ffiTyHeadNameWith" ((PVar "aliases") (PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTyWith") (EVar "aliases")) (EVar "ty")) (arm (PRec "TyCon" ((rf "tyConName" (PVar "n"))) false) () (EVar "n")) (arm (PCon "TyApp" (PVar "a") PWild) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "a"))) (arm (PCon "TyVar" PWild) () (ELit (LString "_"))) (arm (PCon "TyConstrained" PWild (PVar "t")) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t"))) (arm (PCon "TyEffect" PWild PWild (PVar "t")) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t"))) (arm (PCon "TyNamed" PWild (PVar "t") PWild) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t"))) (arm (PCon "TyQual" (PVar "t") PWild PWild) () (EApp (EApp (EVar "ffiTyHeadNameWith") (EVar "aliases")) (EVar "t"))) (arm (PCon "TyFun" PWild PWild) () (ELit (LString "->"))) (arm PWild () (ELit (LString "?")))))
(DTypeSig true "ffiExternTypeRowsWith" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "ffiExternTypeRowsWith" ((PVar "rows") (PVar "xs0")) (ELetGroup ((lgb "aliases" (clause () (EApp (EVar "aliasTable") (EVar "rows")))) (lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DExtern" (PVar "d")) (PVar "rest"))) (EBinOp "::" (ETuple (EFieldAccess (EVar "d") "edName") (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EFieldAccess (EVar "b") "ebHost") (EFieldAccess (EVar "b") "ebSymbol")))) (EApp (EVar "externBindings") (EVar "d"))) (ETuple (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EFieldAccess (EVar "d") "edTy")) (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EFieldAccess (EVar "d") "edTy"))))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DAttrib" PWild (PVar "inner")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "inner") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ffiCheckExternSig" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "ffiCheckExternSig" ((PVar "mctx") (PVar "n") (PVar "fb") (PVar "ty0")) (ELetGroup ((lgb "go" (clause ((PVar "ty")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "ty")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EVar "go") (EVar "inner"))) (arm (PCon "TyFun" (PVar "a") (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "ffiCheckExternPos") (EVar "mctx")) (EVar "n")) (EVar "fb")) (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "r"))))) (arm (PCon "TyEffect" PWild PWild (PVar "inner")) () (EApp (EVar "go") (EVar "inner"))) (arm (PVar "t") () (EApp (EApp (EApp (EApp (EVar "ffiCheckExternPos") (EVar "mctx")) (EVar "n")) (EVar "fb")) (EVar "t"))))))) (EApp (EVar "go") (EVar "ty0"))))
(DTypeSig false "ffiCheckExternPos" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "ffiCheckExternPos" ((PVar "mctx") (PVar "n") (PVar "fb") (PVar "t")) (EIf (EApp (EApp (EVar "ffiCrossableTy") (EVar "mctx")) (EVar "t")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TFfiNoncrossable")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "fb"))) (EApp (EApp (EVar "ffiNonCrossableMsg") (EVar "n")) (EVar "t"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ffiCheckExternsLabelled" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "ffiCheckExternsLabelled" ((PVar "_mctx") (PCon "False") PWild) (ELit LUnit))
(DFunDef false "ffiCheckExternsLabelled" ((PVar "mctx") (PCon "True") (PVar "ds")) (EApp (EApp (EVar "ffiCheckLabelsGo") (EVar "mctx")) (EApp (EVar "externDecls") (EVar "ds"))))
(DTypeSig false "ffiCheckLabelsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "ffiCheckLabelsGo" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "ffiCheckLabelsGo" ((PVar "mctx") (PCons (PCon "DExtern" (PVar "d")) (PVar "rest"))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "ffiRowBeforeLastArrow") (EVar "mctx")) (EFieldAccess (EVar "d") "edTy")) (EApp (EApp (EVar "pushFfiDiag") (EVar "mctx")) (EApp (EVar "ffiEarlyRowDiag") (EVar "d"))) (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "pushFfiDiag") (EVar "mctx"))) (EApp (EApp (EVar "ffiDeclarationDiags") (EVar "d")) (EApp (EApp (EVar "ffiDeclaredRow") (EVar "mctx")) (EFieldAccess (EVar "d") "edTy"))))) (DoExpr (EApp (EApp (EVar "ffiCheckLabelsGo") (EVar "mctx")) (EVar "rest")))))
(DFunDef false "ffiCheckLabelsGo" ((PVar "mctx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "ffiCheckLabelsGo") (EVar "mctx")) (EVar "rest")))
(DTypeSig false "ffiRowBeforeLastArrow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "ffiRowBeforeLastArrow" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PCon "TyConstrained" PWild (PVar "inner")) () (EApp (EApp (EVar "ffiRowBeforeLastArrow") (EVar "mctx")) (EVar "inner"))) (arm (PCon "TyFun" PWild (PVar "r")) () (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "r")) (arm (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "inner")) () (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "inner")) (arm (PCon "TyFun" PWild PWild) () (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "atoms"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "tails")))) (EApp (EApp (EVar "ffiRowBeforeLastArrow") (EVar "mctx")) (EVar "inner")))) (arm PWild () (EVar "False")))) (arm (PVar "later") () (EApp (EApp (EVar "ffiRowBeforeLastArrow") (EVar "mctx")) (EVar "later"))))) (arm PWild () (EVar "False"))))
(DTypeSig true "ffiCheckExternSymbols" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "ffiCheckExternSymbols" ((PVar "_mctx") (PCon "False") PWild) (ELit LUnit))
(DFunDef false "ffiCheckExternSymbols" ((PVar "mctx") (PCon "True") (PVar "ds")) (EApp (EApp (EDictApp "each") (EApp (EVar "bindForeignSymbol") (EVar "mctx"))) (EApp (EApp (EApp (EVar "foreignSymbolsOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "ds"))))
(DTypeSig true "foreignSymbolsOf" (TyFun (TyCon "AliasTable") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol")))))))
(DFunDef false "foreignSymbolsOf" ((PVar "aliases") (PVar "mid") (PVar "decls")) (ELetGroup ((lgb "symbolsIn" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "symbolsIn") (EVar "d"))) (clause ((PCon "DExtern" (PVar "d"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "b") (ERecordCreate "ForeignSymbol" ((fa "fsExtern" (EFieldAccess (EVar "d") "edName")) (fa "fsModule" (EVar "mid")) (fa "fsHeads" (ETuple (EApp (EApp (EVar "ffiSigArgHeadsWith") (EVar "aliases")) (EFieldAccess (EVar "d") "edTy")) (EApp (EApp (EVar "ffiSigRetHeadWith") (EVar "aliases")) (EFieldAccess (EVar "d") "edTy"))))))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "ebHost") (ELit (LString "c"))))) (EApp (EVar "externBindings") (EVar "d"))))) (clause (PWild) (EListLit)))) (EApp (EApp (EDictApp "flatMap") (EVar "symbolsIn")) (EVar "decls"))))
(DTypeSig false "symbolRival" (TyFun (TyCon "GraphCtx") (TyFun (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol")) (TyApp (TyCon "Option") (TyCon "ForeignSymbol")))))
(DFunDef false "symbolRival" ((PVar "gctx") (PTuple (PVar "b") (PVar "sym"))) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ebSymbol")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "foreignSymbolsRef") "value")) (arm (PCon "Some" (PVar "first")) ((GBool (EBinOp "/=" (EFieldAccess (EVar "first") "fsHeads") (EFieldAccess (EVar "sym") "fsHeads")))) (EApp (EVar "Some") (EVar "first"))) (arm PWild () (EVar "None"))))
(DTypeSig false "claimSymbol" (TyFun (TyCon "GraphCtx") (TyFun (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol")) (TyCon "Unit"))))
(DFunDef false "claimSymbol" ((PVar "gctx") (PTuple (PVar "b") (PVar "sym"))) (EBlock (DoLet false false (PVar "owners") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "foreignSymbolsRef") "value")) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "b") "ebSymbol")) (EVar "owners"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "foreignSymbolsRef")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ebSymbol")) (EVar "sym")) (EVar "owners"))) (ELit LUnit)))))
(DTypeSig true "claimSymbols" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol"))) (TyCon "Bool"))))
(DFunDef false "claimSymbols" ((PVar "gctx") (PVar "syms")) (EBlock (DoLet false false (PVar "free") (EApp (EApp (EVar "allList") (ELam ((PVar "s")) (EApp (EVar "isNone") (EApp (EApp (EVar "symbolRival") (EVar "gctx")) (EVar "s"))))) (EVar "syms"))) (DoExpr (EIf (EVar "free") (EApp (EApp (EDictApp "each") (EApp (EVar "claimSymbol") (EVar "gctx"))) (EVar "syms")) (ELit LUnit))) (DoExpr (EVar "free"))))
(DTypeSig false "bindForeignSymbol" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "ExternBind") (TyCon "ForeignSymbol")) (TyCon "Unit"))))
(DFunDef false "bindForeignSymbol" ((PVar "mctx") (PTuple (PVar "b") (PVar "sym"))) (EMatch (EApp (EApp (EVar "symbolRival") (EFieldAccess (EVar "mctx") "mcGraph")) (ETuple (EVar "b") (EVar "sym"))) (arm (PCon "None") () (EApp (EApp (EVar "claimSymbol") (EFieldAccess (EVar "mctx") "mcGraph")) (ETuple (EVar "b") (EVar "sym")))) (arm (PCon "Some" (PVar "first")) () (EBlock (DoLet false false (PVar "owner") (EIf (EBinOp "==" (EFieldAccess (EVar "first") "fsModule") (EFieldAccess (EVar "sym") "fsModule")) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "first") "fsModule")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TFfiSymbolSignature")) (EApp (EVar "Some") (EFieldAccess (EVar "b") "ebLoc"))) (EApp (EApp (EApp (EApp (EVar "ffiSymbolSignatureMsg") (ETuple (EFieldAccess (EVar "sym") "fsExtern") (EFieldAccess (EVar "sym") "fsHeads"))) (EFieldAccess (EVar "b") "ebSymbol")) (ETuple (EFieldAccess (EVar "first") "fsExtern") (EFieldAccess (EVar "first") "fsHeads"))) (EVar "owner"))))))))
(DTypeSig false "pushFfiDiag" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "FfiDiag") (TyCon "Unit"))))
(DFunDef false "pushFfiDiag" ((PVar "mctx") (PCon "FfiDiag" (PVar "code") (PVar "loc") (PVar "msg"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "msg")))
(DTypeSig true "externDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "externDecls" ((PList)) (EListLit))
(DFunDef false "externDecls" ((PCons (PAs "d" (PCon "DExtern" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "d") (EApp (EVar "externDecls") (EVar "rest"))))
(DFunDef false "externDecls" ((PCons PWild (PVar "rest"))) (EApp (EVar "externDecls") (EVar "rest")))
(DTypeSig true "nonGeneratedExternDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "nonGeneratedExternDecls" ((PList)) (EListLit))
(DFunDef false "nonGeneratedExternDecls" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EVar "generatedExternSpelling") (EVar "n"))) (EApp (EVar "nonGeneratedExternDecls") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "nonGeneratedExternDecls" ((PCons (PVar "d") (PVar "rest"))) (EBinOp "::" (EVar "d") (EApp (EVar "nonGeneratedExternDecls") (EVar "rest"))))
(DTypeSig true "directExternSigs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "directExternSigs" ((PList)) (EListLit))
(DFunDef false "directExternSigs" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n")) (rf "edTy" (PVar "ty"))) true)) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EVar "ty")) (EApp (EVar "directExternSigs") (EVar "rest"))))
(DFunDef false "directExternSigs" ((PCons PWild (PVar "rest"))) (EApp (EVar "directExternSigs") (EVar "rest")))
(DTypeSig true "declExternNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declExternNames" ((PVar "decls")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "directExternSigs") (EVar "decls"))))
