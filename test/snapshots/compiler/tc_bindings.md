# META
source_lines=77
stages=DESUGAR,MARK
# SOURCE
-- tc_bindings: what a value name is bound to: in the environment, among the bindings a
-- module exports, among those an import brings to a module's check, and in the table hover
-- reads.  Data only.
--
-- Closure rule: `tc_slots` is the one `tc_*` module this may import.

import types.tc_slots.{CDeclared(..), MethodSchemeRow(..)}
import frontend.ast.{BinderId(..), Ident(..), Loc(..)}
import types.repr.{Mono(..), Scheme(..), VecObl(..)}
import support.ordmap.{OrdMap}
import types.evidence.{ScopeId(..)}

public export data ValueScheme = ValueScheme {
  vsScheme : Scheme,
  vsDeclared : Option CDeclared,
}

-- ebBuiltBy — the constructor that built the binding's value, known where an
--   as-pattern bound the name over that constructor's pattern (`x@(C ..)`),
--   with that as-pattern's binder.  Every other binding of a name has none, so
--   a shadowing one forgets it.
public export data EnvBinding = EnvBinding {
  ebValue : ValueScheme,
  ebMethodRow : Option MethodSchemeRow,
  ebStandalone : Option ValueScheme,
  ebBuiltBy : Option (BinderId, Ident),
}

public export data ScopedScheme = ScopedScheme {
  ssName : String,
  ssScheme : Scheme,
  ssScope : ScopeId,
}

-- Import selection precedes the ordinary environment's last-write overlay.
-- A name can export both a method and a standalone. Preserve both schemes and
-- their shared cells; neither spelling nor type shape identifies the supplier.
public export data ModuleBindings = ModuleBindings {
  mbSchemes : List (String, Scheme),
  -- Only standalone definitions owned by this module, before method overlays.
  mbStandaloneSchemes : OrdMap Scheme,
  -- What each interface method's scheme requires of a use, by `methodContextKey`: the
  -- interface's own predicate, and the method's context.
  mbMethodContexts : OrdMap (List VecObl),
}

-- [xbExtern]: the binding is a foreign declaration, which takes no grant ahead of
-- its arguments however its scheme reads.
public export data ExportBinding = ExportBinding {
  xbScheme : Scheme,
  xbStandalone : Option Scheme,
  xbExtern : Bool,
  xbDictionary : Bool,
}

-- A local binder as the hover table keeps it: [lbContext] is the predicates its
-- scheme generalized over, empty for a binder that generalizes nothing.
public export data LocalBinder = LocalBinder {
  lbName : String,
  lbLoc : Option Loc,
  lbMono : Mono,
  lbContext : List VecObl,
}

public export data ModuleSeed = ModuleSeed {
  msSchemes : List (String, Scheme),
  msImportedValues : OrdMap Scheme,
  -- every value name an import of the module supplies
  msImportedNames : OrdMap Unit,
  -- the imported names that denote an extern
  msImportedExterns : OrdMap Unit,
  msImportedDictNames : List String,
  -- by every name an import supplies, the key of the declaration its row is
  -- (`importSupplierKey`, `types/typecheck.mdk`), or `None` for a row the import
  -- form does not bind; `None` for the whole table in a seed no import made
  msSuppliers : Option (OrdMap (Option String)),
}
# DESUGAR
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "MethodSchemeRow" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Ident" true) (mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DData Public "ValueScheme" () ((variant "ValueScheme" (ConNamed (field "vsScheme" (TyCon "Scheme")) (field "vsDeclared" (TyApp (TyCon "Option") (TyCon "CDeclared")))))) ())
(DData Public "EnvBinding" () ((variant "EnvBinding" (ConNamed (field "ebValue" (TyCon "ValueScheme")) (field "ebMethodRow" (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))) (field "ebStandalone" (TyApp (TyCon "Option") (TyCon "ValueScheme"))) (field "ebBuiltBy" (TyApp (TyCon "Option") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))))) ())
(DData Public "ScopedScheme" () ((variant "ScopedScheme" (ConNamed (field "ssName" (TyCon "String")) (field "ssScheme" (TyCon "Scheme")) (field "ssScope" (TyCon "ScopeId"))))) ())
(DData Public "ModuleBindings" () ((variant "ModuleBindings" (ConNamed (field "mbSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "mbStandaloneSchemes" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "mbMethodContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))))) ())
(DData Public "ExportBinding" () ((variant "ExportBinding" (ConNamed (field "xbScheme" (TyCon "Scheme")) (field "xbStandalone" (TyApp (TyCon "Option") (TyCon "Scheme"))) (field "xbExtern" (TyCon "Bool")) (field "xbDictionary" (TyCon "Bool"))))) ())
(DData Public "LocalBinder" () ((variant "LocalBinder" (ConNamed (field "lbName" (TyCon "String")) (field "lbLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "lbMono" (TyCon "Mono")) (field "lbContext" (TyApp (TyCon "List") (TyCon "VecObl")))))) ())
(DData Public "ModuleSeed" () ((variant "ModuleSeed" (ConNamed (field "msSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "msImportedValues" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "msImportedNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msImportedExterns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msImportedDictNames" (TyApp (TyCon "List") (TyCon "String"))) (field "msSuppliers" (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String")))))))) ())
# MARK
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "MethodSchemeRow" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Ident" true) (mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DData Public "ValueScheme" () ((variant "ValueScheme" (ConNamed (field "vsScheme" (TyCon "Scheme")) (field "vsDeclared" (TyApp (TyCon "Option") (TyCon "CDeclared")))))) ())
(DData Public "EnvBinding" () ((variant "EnvBinding" (ConNamed (field "ebValue" (TyCon "ValueScheme")) (field "ebMethodRow" (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))) (field "ebStandalone" (TyApp (TyCon "Option") (TyCon "ValueScheme"))) (field "ebBuiltBy" (TyApp (TyCon "Option") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))))) ())
(DData Public "ScopedScheme" () ((variant "ScopedScheme" (ConNamed (field "ssName" (TyCon "String")) (field "ssScheme" (TyCon "Scheme")) (field "ssScope" (TyCon "ScopeId"))))) ())
(DData Public "ModuleBindings" () ((variant "ModuleBindings" (ConNamed (field "mbSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "mbStandaloneSchemes" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "mbMethodContexts" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))))) ())
(DData Public "ExportBinding" () ((variant "ExportBinding" (ConNamed (field "xbScheme" (TyCon "Scheme")) (field "xbStandalone" (TyApp (TyCon "Option") (TyCon "Scheme"))) (field "xbExtern" (TyCon "Bool")) (field "xbDictionary" (TyCon "Bool"))))) ())
(DData Public "LocalBinder" () ((variant "LocalBinder" (ConNamed (field "lbName" (TyCon "String")) (field "lbLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "lbMono" (TyCon "Mono")) (field "lbContext" (TyApp (TyCon "List") (TyCon "VecObl")))))) ())
(DData Public "ModuleSeed" () ((variant "ModuleSeed" (ConNamed (field "msSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (field "msImportedValues" (TyApp (TyCon "OrdMap") (TyCon "Scheme"))) (field "msImportedNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msImportedExterns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msImportedDictNames" (TyApp (TyCon "List") (TyCon "String"))) (field "msSuppliers" (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "String")))))))) ())
