# META
source_lines=113
stages=DESUGAR,MARK
# SOURCE
-- tc_bodies: the bodies checked against a signature they do not state themselves: an impl's
-- methods, an interface's defaults and the signed members of a binding group, each with the
-- instance of the signature and the scope its body is checked under.  Data only.
--
-- Closure rule: `tc_decl_envs` and `tc_bindings` are the only `tc_*` modules this may import.

import types.tc_decl_envs.{SigVars(..)}
import types.tc_bindings.{EnvBinding(..)}
import frontend.ast.{Loc(..), Require(..), ImplMethod(..)}
import types.repr.{IfaceRef(..), Mono(..)}
import map.{Map}
import types.effect_rows.{Atom(..), EffRow(..)}
import types.effect_bindings.{BindingSummary(..)}
import types.evidence.{ScopeId(..)}

public export data ScopedImplMethod = ScopedImplMethod {
  simMethod : ImplMethod,
  simScope : ScopeId,
}

-- Which kind of method body `inferMethodBody` is checking.  An impl body answers
-- for one instance head, in the scope `scopeImplMethods` minted for it beside its
-- siblings.  A default body is inferred once, for every instance that inherits
-- it, in a scope of its own where the receiver is a given.  The kind is not an
-- optional site: each differing step names the case it serves.
-- lint-disable-next-line rule-clone-type
public export data MethodBodyKind = ImplBody ImplBodySite | DefaultBody

-- An impl body's site.  [ibImplTvMap] and [ibHeadSig] are the head's scope: its
-- type variables, and its row variables and authority binders.
public export data ImplBodySite = ImplBodySite {
  ibImplTvMap : List (String, Mono),
  ibHeadSig : SigVars,
  ibHeadMonos : List Mono,
  ibRequires : List Require,
  ibScope : ScopeId,
}

-- The declared method type instantiated for one body.
--   * [mbiSurvivors]: the caller-owned type variables W3 requires to survive the
--     body: the non-head variables of an impl body, every signature variable of a
--     default body (the default must be parametric in the receiver too).
--   * [mbiNamedVars]: each signature variable name's mono (an impl body maps its
--     interface params to the head monos), which the method-level dictionary givens
--     are published over and the head-prerequisite verdict is read against.
--   * [mbiSigVars]: the signature's row variables and authority binders, which its
--     `=>` context is read under as its body was.
--   * [mbiCheckedForce]: read where the body's own forcing row is checked.  An impl
--     body elaborates its written leading row again at that point, so a row naming
--     several tail variables gets a join cell of its own there.
public export data MethodBodyInstance = MethodBodyInstance {
  mbiExpected : Mono,
  mbiContractForce : EffRow,
  mbiCheckedForce : Unit -> EffRow,
  mbiSigVars : SigVars,
  mbiSurvivors : List (String, Mono),
  mbiDeclared : List (String, Mono),
  mbiNamedVars : List (String, Mono),
}

-- What checking a body against its declared type reports to the steps after it.
-- [mbcLaundered] reads, once the body's goals are settled, the atoms its arrows took into
-- a declared row.  [mbcPerformedAt] is the span of the call that ran an effect variable,
-- in a body that collects them (`dcPerformSites`).
public export data MethodBodyCheck = MethodBodyCheck {
  mbcLaundered : Unit -> List Atom,
  mbcEagerIndexed : List String,
  mbcPerformedAt : Option Loc,
}

-- The rows and the authorities that a declaration names, by id.
public export data DeclaredIndices = DeclaredIndices {
  dxRows : Map Int Unit,
  dxAuths : Map Int Unit,
}

-- [smDeclaredVars]: every variable the member's declared type leaves to a caller,
-- under its written name: a type variable, a row (`TEff`) or an authority
-- (`TAuth`).
public export data ScopedMember = ScopedMember {
  smName : String,
  smMono : Mono,
  smOwned : BindingSummary,
  smDeclared : Ref DeclaredIndices,
  smDeclaredVars : Ref (List (String, Mono)),
  smSigned : Ref Bool,
  smRecursive : Ref (Option EnvBinding),
  smForce : Option EffRow,
  smForceBound : Ref (Option EffRow),
  smScope : ScopeId,
}

-- A signed member's `=>` context at the instance its body is checked against.
-- [crSigVars] is that instance's table: the context is read under the variables
-- the signature's body was.
public export data ConstraintReg = ConstraintReg {
  crName : String,
  crScope : ScopeId,
  crSigVars : SigVars,
  crIfaceMonos : List (IfaceRef, List Mono),
  crArgVecs : List (List Mono),
}

-- What a binding's scheme does with the authorities of its type.
public export data BindingRole =
  -- an unsigned binding that generalizes: it quantifies them
  | RoleQuantifies
  -- one the value restriction keeps monomorphic: they are the enclosing
  -- scope's, which bounds them at its uses
  | RoleMonomorphic
  -- a signed binding: it publishes its signature, whose universals are rigid
  -- in its own scope and never leave it
  | RoleDeclared
# DESUGAR
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "SigVars" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Require" true) (mem "ImplMethod" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DData Public "ScopedImplMethod" () ((variant "ScopedImplMethod" (ConNamed (field "simMethod" (TyCon "ImplMethod")) (field "simScope" (TyCon "ScopeId"))))) ())
(DData Public "MethodBodyKind" () ((variant "ImplBody" (ConPos (TyCon "ImplBodySite"))) (variant "DefaultBody" (ConPos))) ())
(DData Public "ImplBodySite" () ((variant "ImplBodySite" (ConNamed (field "ibImplTvMap" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "ibHeadSig" (TyCon "SigVars")) (field "ibHeadMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "ibRequires" (TyApp (TyCon "List") (TyCon "Require"))) (field "ibScope" (TyCon "ScopeId"))))) ())
(DData Public "MethodBodyInstance" () ((variant "MethodBodyInstance" (ConNamed (field "mbiExpected" (TyCon "Mono")) (field "mbiContractForce" (TyCon "EffRow")) (field "mbiCheckedForce" (TyFun (TyCon "Unit") (TyCon "EffRow"))) (field "mbiSigVars" (TyCon "SigVars")) (field "mbiSurvivors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mbiDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mbiNamedVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))) ())
(DData Public "MethodBodyCheck" () ((variant "MethodBodyCheck" (ConNamed (field "mbcLaundered" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "Atom")))) (field "mbcEagerIndexed" (TyApp (TyCon "List") (TyCon "String"))) (field "mbcPerformedAt" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "DeclaredIndices" () ((variant "DeclaredIndices" (ConNamed (field "dxRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "dxAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DData Public "ScopedMember" () ((variant "ScopedMember" (ConNamed (field "smName" (TyCon "String")) (field "smMono" (TyCon "Mono")) (field "smOwned" (TyCon "BindingSummary")) (field "smDeclared" (TyApp (TyCon "Ref") (TyCon "DeclaredIndices"))) (field "smDeclaredVars" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (field "smSigned" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "smRecursive" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "EnvBinding")))) (field "smForce" (TyApp (TyCon "Option") (TyCon "EffRow"))) (field "smForceBound" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "EffRow")))) (field "smScope" (TyCon "ScopeId"))))) ())
(DData Public "ConstraintReg" () ((variant "ConstraintReg" (ConNamed (field "crName" (TyCon "String")) (field "crScope" (TyCon "ScopeId")) (field "crSigVars" (TyCon "SigVars")) (field "crIfaceMonos" (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) (field "crArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "BindingRole" () ((variant "RoleQuantifies" (ConPos)) (variant "RoleMonomorphic" (ConPos)) (variant "RoleDeclared" (ConPos))) ())
# MARK
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "SigVars" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Require" true) (mem "ImplMethod" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DData Public "ScopedImplMethod" () ((variant "ScopedImplMethod" (ConNamed (field "simMethod" (TyCon "ImplMethod")) (field "simScope" (TyCon "ScopeId"))))) ())
(DData Public "MethodBodyKind" () ((variant "ImplBody" (ConPos (TyCon "ImplBodySite"))) (variant "DefaultBody" (ConPos))) ())
(DData Public "ImplBodySite" () ((variant "ImplBodySite" (ConNamed (field "ibImplTvMap" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "ibHeadSig" (TyCon "SigVars")) (field "ibHeadMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "ibRequires" (TyApp (TyCon "List") (TyCon "Require"))) (field "ibScope" (TyCon "ScopeId"))))) ())
(DData Public "MethodBodyInstance" () ((variant "MethodBodyInstance" (ConNamed (field "mbiExpected" (TyCon "Mono")) (field "mbiContractForce" (TyCon "EffRow")) (field "mbiCheckedForce" (TyFun (TyCon "Unit") (TyCon "EffRow"))) (field "mbiSigVars" (TyCon "SigVars")) (field "mbiSurvivors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mbiDeclared" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mbiNamedVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))) ())
(DData Public "MethodBodyCheck" () ((variant "MethodBodyCheck" (ConNamed (field "mbcLaundered" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "Atom")))) (field "mbcEagerIndexed" (TyApp (TyCon "List") (TyCon "String"))) (field "mbcPerformedAt" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "DeclaredIndices" () ((variant "DeclaredIndices" (ConNamed (field "dxRows" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "dxAuths" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DData Public "ScopedMember" () ((variant "ScopedMember" (ConNamed (field "smName" (TyCon "String")) (field "smMono" (TyCon "Mono")) (field "smOwned" (TyCon "BindingSummary")) (field "smDeclared" (TyApp (TyCon "Ref") (TyCon "DeclaredIndices"))) (field "smDeclaredVars" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (field "smSigned" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "smRecursive" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "EnvBinding")))) (field "smForce" (TyApp (TyCon "Option") (TyCon "EffRow"))) (field "smForceBound" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "EffRow")))) (field "smScope" (TyCon "ScopeId"))))) ())
(DData Public "ConstraintReg" () ((variant "ConstraintReg" (ConNamed (field "crName" (TyCon "String")) (field "crScope" (TyCon "ScopeId")) (field "crSigVars" (TyCon "SigVars")) (field "crIfaceMonos" (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) (field "crArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "BindingRole" () ((variant "RoleQuantifies" (ConPos)) (variant "RoleMonomorphic" (ConPos)) (variant "RoleDeclared" (ConPos))) ())
