# META
source_lines=129
stages=DESUGAR,MARK
# SOURCE
-- tc_grant_state: the capability grants a check records: the binders and occurrences that
-- carry one, the state that holds them, and the format of its keys.  What a binding grants is
-- `tc_grants`'s, the rewrite of the tree `tc_elab`'s.
--
-- Closure rule: this module imports no other `tc_*` module.

import types.repr.{Mono(..), Scheme(..)}
import support.ordmap.{OrdMap, omDelete, omInsert}
import map.{Map}
import types.effect_rows.{EffRow(..), Effvar(..)}
import types.effect_authority.{Authority(..)}

-- ── authority grants (EFFECTS-SEMANTICS §8) ──────────────────────────────────
-- A use of a binding whose scheme quantifies authorities receives, for each of
-- them, the authority inference solved at that use, so that the runtime can
-- confine a file path to what the program was granted.  The pipeline is the
-- dictionary one with a different payload: the marker gives every such use an
-- `EDictAt` identity (`mintGrantOnly` when the name takes no dictionary),
-- inference records the use's authority cells under that id (`inferGrantedAt`),
-- and `grantPass` applies the solved authorities as ordinary `List String`
-- terms.  A source binding takes one leading parameter per quantified authority,
-- after its dictionary parameters.  A parameterized file extern and an interface
-- method take them after their value arguments, which is why every use of one
-- is saturated: a method's leading arguments are the ones dispatch reads.
--
-- A source binding whose type names a bounded label beside a row variable it
-- quantifies takes a tail grant for the pair, after its authorities: what the
-- variable stands for at the call, of that label (EFFECTS-SEMANTICS §2.3).  Its id
-- is `tailGrantId`'s, which no authority variable has, so the binder tables and a
-- recursive use carry it as they carry an authority's.
--
-- An enclosing binder whose own parameter a grant forwards: a top-level or local
-- binding, or a method body (its parameter name and the ids it binds).
public export data GrantBinder =
  | TopGrantBinder String String
  | LocalGrantBinder String
  | BodyGrantBinder String (List Int)

-- One recorded use: its callee, the authority cells it instantiated (in grant
-- order), or, for a use inside the callee's own recursive group, the callee's
-- own quantified ids; the value arity after which a file extern
-- takes its grants; the binders enclosing the use, innermost first; and, for
-- each tail grant the callee takes after its authorities, the label and the row
-- the use instantiated that tail with.
public export data GrantOcc = GrantOcc {
  goCallee : String,
  goCells : List Authority,
  goRecIds : List Int,
  goTrailing : Option Int,
  goChain : List GrantBinder,
  goTails : List (String, EffRow),
}

-- An interface method that takes grants: the value arity its written type
-- spells, the binder names of its authorities in grant order, and the number of
-- tail grants that follow them.
public export data MethodGrant = MethodGrant {
  mgArity : Int,
  mgNames : List String,
  mgTails : Int,
}

-- What a use of a name denotes, for its grants: a source binding (grants lead its
-- arguments), a catalog file extern (grants follow its value arguments), or a
-- binding that takes none (any other extern).
public export data GrantCallee = SourceCallee | FileExternCallee | NoGrantCallee

-- The grant state of one lineage (`Lineage`), so a row outlives the drive that wrote it.
-- Each table is kept by what its key is:
--   * each drive starts empty occurrence tables (`gsOccs`, `gsGrantOnly`).
--     A saved module restores the rows under its evidence ordinals;
--   * a variable id or scope ordinal the drive mints afresh (`gsSourceless`, `gsBodies`, and
--     `lasQuantified` of the binder names) and a module's file-bound site (`gsBounds`,
--     `gsValueBounds`) are cleared when the lineage starts (`graphLineageRun`); a
--     served module's sourceless ids and bounds come back with its trees;
--   * a name a module owns (`mid|name` in `gsTopIds`, a renamed local `x$mid$decl$k$lb`
--     in `lasBinders`, `lasRecOccs` and `gsLocalIds`, `mid::Iface#method` in
--     `gsMethods`) is minted again by every check of that module id, so each check
--     and each tree serve of the module replaces the row under every such key it
--     decides, deleting the rows it has none for (`setGrantIds`, `forgetLocalRows`
--     in `types/module_interface.mdk`).
-- The `gsLast*` and `gsPassing*` cells are set before each read.
public export data GrantState = GrantState {
  -- keyed by the use's evidence ordinal
  gsOccs : Ref (Map Int GrantOcc),
  -- the uses the marker identified for their grants alone
  gsGrantOnly : Ref (Map Int Unit),
  -- `mid|name` of a top-level binder, and a renamed local binder: the ids its
  -- scheme quantifies, in grant order
  gsTopIds : Ref (OrdMap (List Int)),
  gsLocalIds : Ref (OrdMap (List Int)),
  -- `iface word#method` of an interface method that takes grants
  gsMethods : Ref (OrdMap MethodGrant),
  -- a method body's scope ordinal: its grant binder
  gsBodies : Ref (Map Int GrantBinder),
  -- the scheme and authority substitution of the last value instantiation, with
  -- its row substitution, and of the last method candidate's
  gsLastInst : Ref (Option (Scheme, List (Int, Authority), List (Int, Ref Effvar))),
  gsLastMethodInst : Ref (Option (Scheme, List (Int, Authority), List (Int, Ref Effvar))),
  -- the authority variables no caller supplies: an existential a pattern opened,
  -- and an instance head's index inside the instance's method bodies
  gsSourceless : Ref (Map Int Unit),
  gsFresh : Ref Int,
  gsBounds : Ref (OrdMap (List (EffRow, List GrantBinder))),
  gsValueBounds : Ref (OrdMap (List (Mono, List GrantBinder))),
  gsPassingModule : Ref String,
  -- the rows of `gsValueBounds` that are the passing module's
  gsPassingValueBounds : Ref (OrdMap (List (Mono, List GrantBinder))),
  -- the sites of the passing module whose bound the pass has placed: of a value, of a body
  gsPlacedValues : Ref (OrdMap Unit),
  gsPlacedBodies : Ref (OrdMap Unit),
}

-- The key a top-level binder's grant ids are recorded under.
export
grantTopKey : String -> String -> String
grantTopKey mid n = "\{mid}|\{n}"

-- Record [ids] as the grant ids under [key], or delete its row when [ids] is empty:
-- no binder that takes no grant has a row.
export
setGrantIds : Ref (OrdMap (List Int)) -> (String, List Int) -> Unit
setGrantIds table (key, []) = table := omDelete key table.value
setGrantIds table (key, ids) = table := omInsert key ids table.value

-- The key an interface method's grants are recorded under.
export
methodGrantKey : String -> String -> String
methodGrantKey ifaceWord method = "\{ifaceWord}#\{method}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omInsert" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true))))
(DData Public "GrantBinder" () ((variant "TopGrantBinder" (ConPos (TyCon "String") (TyCon "String"))) (variant "LocalGrantBinder" (ConPos (TyCon "String"))) (variant "BodyGrantBinder" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DData Public "GrantOcc" () ((variant "GrantOcc" (ConNamed (field "goCallee" (TyCon "String")) (field "goCells" (TyApp (TyCon "List") (TyCon "Authority"))) (field "goRecIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "goTrailing" (TyApp (TyCon "Option") (TyCon "Int"))) (field "goChain" (TyApp (TyCon "List") (TyCon "GrantBinder"))) (field "goTails" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow"))))))) ())
(DData Public "MethodGrant" () ((variant "MethodGrant" (ConNamed (field "mgArity" (TyCon "Int")) (field "mgNames" (TyApp (TyCon "List") (TyCon "String"))) (field "mgTails" (TyCon "Int"))))) ())
(DData Public "GrantCallee" () ((variant "SourceCallee" (ConPos)) (variant "FileExternCallee" (ConPos)) (variant "NoGrantCallee" (ConPos))) ())
(DData Public "GrantState" () ((variant "GrantState" (ConNamed (field "gsOccs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "GrantOcc")))) (field "gsGrantOnly" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "gsTopIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "gsLocalIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "gsMethods" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "MethodGrant")))) (field "gsBodies" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "GrantBinder")))) (field "gsLastInst" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) (field "gsLastMethodInst" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) (field "gsSourceless" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "gsFresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "gsBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsValueBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsPassingModule" (TyApp (TyCon "Ref") (TyCon "String"))) (field "gsPassingValueBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsPlacedValues" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "gsPlacedBodies" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig true "grantTopKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "grantTopKey" ((PVar "mid") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig true "setGrantIds" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit"))))
(DFunDef false "setGrantIds" ((PVar "table") (PTuple (PVar "key") (PList))) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EVar "table") "value"))))
(DFunDef false "setGrantIds" ((PVar "table") (PTuple (PVar "key") (PVar "ids"))) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "ids")) (EFieldAccess (EVar "table") "value"))))
(DTypeSig true "methodGrantKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodGrantKey" ((PVar "ifaceWord") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ifaceWord"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omInsert" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true))))
(DData Public "GrantBinder" () ((variant "TopGrantBinder" (ConPos (TyCon "String") (TyCon "String"))) (variant "LocalGrantBinder" (ConPos (TyCon "String"))) (variant "BodyGrantBinder" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DData Public "GrantOcc" () ((variant "GrantOcc" (ConNamed (field "goCallee" (TyCon "String")) (field "goCells" (TyApp (TyCon "List") (TyCon "Authority"))) (field "goRecIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "goTrailing" (TyApp (TyCon "Option") (TyCon "Int"))) (field "goChain" (TyApp (TyCon "List") (TyCon "GrantBinder"))) (field "goTails" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow"))))))) ())
(DData Public "MethodGrant" () ((variant "MethodGrant" (ConNamed (field "mgArity" (TyCon "Int")) (field "mgNames" (TyApp (TyCon "List") (TyCon "String"))) (field "mgTails" (TyCon "Int"))))) ())
(DData Public "GrantCallee" () ((variant "SourceCallee" (ConPos)) (variant "FileExternCallee" (ConPos)) (variant "NoGrantCallee" (ConPos))) ())
(DData Public "GrantState" () ((variant "GrantState" (ConNamed (field "gsOccs" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "GrantOcc")))) (field "gsGrantOnly" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "gsTopIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "gsLocalIds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))) (field "gsMethods" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "MethodGrant")))) (field "gsBodies" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "GrantBinder")))) (field "gsLastInst" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) (field "gsLastMethodInst" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))) (field "gsSourceless" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "gsFresh" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "gsBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsValueBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsPassingModule" (TyApp (TyCon "Ref") (TyCon "String"))) (field "gsPassingValueBounds" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "GrantBinder"))))))) (field "gsPlacedValues" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "gsPlacedBodies" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig true "grantTopKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "grantTopKey" ((PVar "mid") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig true "setGrantIds" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Unit"))))
(DFunDef false "setGrantIds" ((PVar "table") (PTuple (PVar "key") (PList))) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EVar "table") "value"))))
(DFunDef false "setGrantIds" ((PVar "table") (PTuple (PVar "key") (PVar "ids"))) (EApp (EApp (EVar "$setRef") (EVar "table")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "ids")) (EFieldAccess (EVar "table") "value"))))
(DTypeSig true "methodGrantKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodGrantKey" ((PVar "ifaceWord") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ifaceWord"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
