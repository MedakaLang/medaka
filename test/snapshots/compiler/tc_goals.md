# META
source_lines=322
stages=DESUGAR,MARK
# SOURCE
-- tc_goals: what an occurrence asks of the solver: the obligation it records with its
-- provenance, the goal its evidence site stores, the dictionary applications and method
-- returns that wait for an answer, and the cells the answer is written to.  Data only: the
-- goal store is `tc_solve`'s, the recording of an obligation unification's.
--
-- Closure rule: `tc_decl_envs` and `tc_slots` are the only `tc_*` modules this may import.

import types.tc_slots.{MethodPredicateTemplate(..), PredicateSlot(..)}
import types.tc_decl_envs.{ImplRow(..)}
import frontend.ast.{Ty(..), Route(..), EvId(..), Loc(..)}
import types.repr.{AuthResidual(..), IfaceRef(..), Mono(..)}
import types.effect_rows.{EffRow(..), Effvar(..)}
import types.effect_authority.{Authority(..)}
import types.evidence.{ScopeId(..)}
import types.evidence_complete.{Inner(..)}
import types.solver_contract.{ClassPredicate(..), SolverOutcome(..), Wanted(..)}

-- Where an obligation the scoped solver holds was recorded, for its report:
-- the location, the body it judges when it is about what a whole body performs
-- (`ModuleCtx.mcJudged`), the binding, whether an authority obligation is an
-- index row's coverage of an atom rather than one half of an index equality, and whether
-- it is that of a part of a type with no bound, equated with one that has a bound.
public export data ObligationSite = ObligationSite {
  osLoc : Option Loc,
  osBody : Option Loc,
  osFn : String,
  osCovering : Bool,
  osPlainPart : Bool,
}

-- What recorded a dispatch site, with the fields only that shape has (`PendingEntry`).
public export data SiteKind =
  -- return-position site: the EMethodAt impl-dicts ref to fill + the method's full
  -- (un-stripped) type.  The primary mono is the result mono.
  | SKReturn (Ref (List Route)) Mono
  -- an occurrence of a spelling with two or more admitted declarations (S2-DECL
  -- (d)), whose obligation is the admitted set's (`pushAdmittedOccObl`): the
  -- EMethodAt interface-word cell, which the commit writes, then SKReturn's fields.
  | SKAdmittedReturn (Ref String) (Ref (List Route)) Mono
  -- declaration-owned ordinary return: the same immutable request is carried by
  -- the checker obligation and this stamping goal.  The PendingEntry's EvId is the
  -- request's mrrGoalEv; the EMethodAt node's aggregate EvId remains separate.
  | SKExactReturn (Ref (List Route)) MethodReturnRequest
  -- numeric-literal return site: the fixed Num predicate and the full fromInt
  -- occurrence mono.  The ENumLit's one route cell carries the selected word and
  -- its prerequisite routes together until rewriting splits them.
  | SKNumReturn ClassPredicate Mono
  -- arg-position stamp: the EMethodAt impl-dicts ref + the method's full
  -- (un-stripped) occurrence mono.  Primary mono = arg mono, which is the receiver alone;
  -- the interface's whole parameter vector is read off the full one
  -- (`ifaceParamMonos`).  The last field is the occurrence's goal variable for each typaram its type never
  -- mentions (`methodOmittedVars`), which the full mono cannot recover.
  | SKArg (Ref (List Route)) Mono (List (String, Mono))
  -- operator (EBinOp/EUnOp) site.  Primary mono = operand mono.  The goal's kind says
  -- whether it is binary.
  | SKOp
  -- arithmetic operator site whose fixed prelude Num predicate is known at the
  -- producer.  The predicate supplies the declaration identity and complete dispatch
  -- vector.
  | SKPredicateOp ClassPredicate

-- One dispatch site waiting for its route, whatever recorded it.
public export data PendingEntry = PendingEntry {
  peName : String,  -- the method, whose spelling an operator or a literal site shares
  peRoute : Ref Route,  -- the cell the site's resolver stamps
  peMono : Mono,  -- the primary discriminating mono
  peKind : SiteKind,
  -- the span of the construct around the site when it was recorded (`mcLoc`): the
  -- resolvers run outside every construct, and hand it down as the walk's `sxSite` so that
  -- an ambiguity is reported where the goal was posed
  peLoc : Option Loc,
  peScope : ScopeId,  -- the scope the site's goal is posed in, whose givens can answer it
  -- the site's evidence id, minted where the entry is built
  peEv : EvId,
}

-- What a goal of the graph's one channel (`GraphRun.goals`) is for.  Each stamper reads the
-- goals of its kind, newest first.  The numeric literals (`GraphRun.numlitRefs`), which are
-- defaulted and not solved, and the two channels of obligations to check
-- (`ModuleCells.obls`, `ModuleCells.implObls`) are not on it.
public export data GoalKind =
  | GKReturnSite
  | GKArgStamp
  | GKBinopSite
  | GKUnopSite
  | GKArithSite
  | GKDictApp
  | GKMethodDict
  | GKRecDictApp

-- The cell a goal's evidence is written to: one route for a site, a list of routes for a
-- dictionary application.
-- lint-disable-next-line rule-clone-type
public export data EvDest = EvRoute (Ref Route) | EvRoutes (Ref (List Route))

-- What a goal's stamper needs beyond the destination.
public export data GoalPayload =
  | GPSite String Mono SiteKind
  | GPArith Mono
  | GPDictApp PendingDictApp
  | GPMethodDict PendingMethodDict
  | GPRecDictApp RecDictApp

public export data Obligation = Obligation {
  oKind : GoalKind,
  oDest : EvDest,
  -- The identity this goal's solution is PUBLISHED under, alongside the
  -- cell it is written through.  Carried in from the goal's carrier rather than
  -- minted here, so the id names the site and not the moment the goal was queued.
  oEv : EvId,
  -- The tree node the goal answers for: a method occurrence, operator, literal or
  -- constrained call.  Several goals share one node (a method occurrence's dispatch and
  -- its method-level constraints), so it is not the id the solution is published under.
  oNode : EvId,
  oLoc : Option Loc,
  oScope : ScopeId,
  oPayload : GoalPayload,
  -- What the stamper built below the destination's top level
  -- (`types/evidence_complete.mdk`'s `Inner`).  A method-cell goal shares its cell's
  -- `ecInner`, as `oDest` shares the cell's route, so a cell several goals write ORs
  -- their notes.
  oInner : Ref Inner,
}

public export data MethodInstantiationSubst = MethodInstantiationSubst {
  misTypeSubst : List (Int, Mono),
  misEffectSubst : List (Int, Ref Effvar),
  misAuthSubst : List (Int, Authority),
}

public export data MethodTrackedInstantiation = MethodTrackedInstantiation {
  mtiBody : Mono,
  mtiForce : EffRow,
  -- the scheme's residual obligations under this occurrence's substitution
  mtiResidual : List AuthResidual,
  mtiSubstitution : MethodInstantiationSubst,
}

-- One complete ordinary-return judgment, owned by the occurrence request.  The
-- selected row is retained only as projection data for route lowering: every match
-- decision is represented by [mrrOutcome], and no consumer may select again.
public export data MethodReturnResolution = MethodReturnResolution {
  mrrWanted : Wanted,
  mrrOutcome : SolverOutcome,
  mrrSelectedRow : Option ImplRow,
}

-- One ordinary method occurrence, tied to the declaration row that supplied its
-- scheme.  The producer instantiates method-level slots immediately from that row and
-- its tracked substitution, then retains only the declaration descriptor and live
-- occurrence.  A marked return site adds the goal id minted at recordSite; the
-- unmarked checker keeps None rather than minting an unconsumed evidence id.
public export data MethodReturnRequest = MethodReturnRequest {
  mrrIface : IfaceRef,
  mrrName : String,
  mrrTyparams : List String,
  mrrType : Ty,
  mrrOccurrence : Mono,
  mrrEnclosing : String,
  mrrLoc : Option Loc,
  mrrScope : ScopeId,
  mrrGoalEv : Option EvId,
  mrrQualifiedBody : Mono,
  mrrPredicateTemplate : MethodPredicateTemplate,
  -- the occurrence's variable for each typaram the declared type never mentions
  -- (`omittedParamVars`); it fills an absent template position only when no given
  -- answers the template (`methodReturnPredicateFromTemplate`)
  mrrOmitted : List (String, Mono),
  mrrResolution : Ref (Option MethodReturnResolution),
}

public export data Predicate = Predicate { iface : IfaceRef, args : List Mono }

-- What recorded an obligation.  Only the trace of the numeric predicates reads it; no check
-- branches on it.
public export data Provenance =
  -- +,-,*,/,%, ==,/=,<,>,<=,>=, ++, unary -  (recordIfaceObligation)
  | POperator
  -- a numeric literal's Num obligation  (inferNumLitBare)
  | PNumLit
  -- a registered interface-method occurrence  (recordImplObligation)
  | PMethodOcc
  -- a constrained-fn call's shattered dict slot / signature constraint occurrence
  | PCallSlot
  -- re-instantiation of a binding's deferred predicate (schemeObligationsRef)
  | PSchemeReinst
  -- a method-level `=>` constraint slot
  | PMethodLevel

-- How an obligation's dispatch vector is obtained.  A call's is known when it is recorded.
-- A method occurrence's is not: `dispatchMonosOf` reads it off the occurrence's type against
-- the declared one, which says something only once improvement, determination and defaulting
-- have settled the cells the two share.  Read when the obligation is recorded it would be
-- empty or too short.
--
-- `pred.args` is empty on an `OpMethodOcc` obligation, and an empty vector passes every
-- check in silence, so a reader that has not matched the projection asks `uOblArgs`.
public export data OblProjection =
  | OpProjected
  -- typarams, declared method type, occurrence, and the occurrence's variable for
  -- each typaram the declared type never mentions (`methodOmittedVars`)
  | OpMethodOcc (List String) Ty Mono (List (String, Mono))
  | OpExactReturn MethodReturnRequest
  | OpNumLit Mono

public export data UObligation = UObligation {
  pred : Predicate,
  originId : Int,
  prov : Provenance,
  loc : Option Loc,
  uoScope : ScopeId,
  oblProj : OblProjection,
}

-- An occurrence of a function that takes dictionaries (`f` where `f : C a => …`): the
-- predicates of its constraints at this use, routed once the use has settled them.
-- [pdaLoc] is the span of the construct around the use when it was recorded, because the
-- resolver runs outside every construct.
public export data PendingDictApp = PendingDictApp {
  -- The goal's OWN cell, minted with the goal.  It is not the
  -- `EDictAt` node's cell: the node carries `pdaEv` and the reader looks that up in
  -- the published table, so this cell is private to the solver — the stampers' write target, read back once
  -- by `recordEvidence` and by nothing outside `compiler/types/typecheck.mdk`.
  pdaRoutesRef : Ref (List Route),
  -- The application's evidence id, taken from the node (`inferDictAt`) and not minted
  -- here, so that the node's lookup finds this goal's answer.
  pdaEv : EvId,
  pdaMonos : List Mono,
  pdaIfaces : List IfaceRef,
  pdaArgVecs : List (List Mono),
  pdaLoc : Option Loc,
  -- the occurrence's own span.  A recursive use of a local is queued only when its
  -- binder generalizes, so there [pdaLoc] is the span of the binding around it.
  pdaAt : Option Loc,
  pdaScope : ScopeId,
  -- the callee as written, which the completeness judgment's diagnostic names
  pdaCallee : String,
  -- the type of this use, which the value restriction asks what is left to generalize
  pdaOccurrence : Mono,
}

-- Method-level-constraint dict-passing.  `methodPredicateSlotsRef` is the sole
-- per-run authority: each method constraint owns one complete PredicateSlot and the
-- stable quantifier positions needed to instantiate it at an occurrence.  Positions
-- survive the separate fresh-id scheme builds used by discovery and elaboration;
-- dictionary cardinality is the number of MethodPredicateSlot records, never the
-- number of bound ids inside a predicate.  The pending method-dict list carries the resulting
-- instantiated PredicateSlots until `resolveMethodDicts` routes them after inference.
--
-- Every row is keyed by `methodSlotKey`: the declaring interface's identity plus the
-- method's declared name, never the bare spelling.  An occurrence reads the row of
-- the declaration its module admits for the spelling (`methodIfaceHere`), so a
-- same-spelled method of another interface, in this module or any other, cannot
-- lend it predicate slots or an arity.  Cross-run snapshots retain the same payload.
public export data PendingMethodDict = PendingMethodDict {
  pmdRoutesRef : Ref (List Route),
  -- This application's evidence id — see `pdaEv`.
  pmdEv : EvId,
  pmdSlots : List PredicateSlot,
  pmdScope : ScopeId,
  -- the method cell's `ecInner`
  pmdInner : Ref Inner,
}

-- self/mutually-recursive constrained-fn call sites.  At such a site the callee's
-- own constraints are not yet registered (its letrec group is still inferring),
-- so funPredicateSlotsRef can't map its routes inline.  Defer them: RecDictApp holds
-- (routes ref to fill, callee name, the enclosing fn's name, whose span
-- `groupCallGoals` reports the call at, and the live occurrence mono).  realizeRecDictApps fills the routes after inference, forwarding the
-- enclosing fn's OWN dict parameter (RDict) for each constraint — the dict already
-- in scope in its body — rather than rebuilding one (which it cannot, the type is
-- still the constraint variable).  Mirrors the reference's recursive_promoted_usages
-- / realize_recursive_dict_apps (Phase 115/136).
-- The last field is this application's evidence id — see `pdaEv`.
public export data RecDictApp =
  RecDictApp (Ref (List Route)) String String Mono ScopeId EvId

-- #2705 (M2 phase 2): the solver's working cells for ONE `EMethodAt` node, keyed by
-- the node's `EvId`.  The node itself carries no cell any more — a reader outside
-- `compiler/types/typecheck.mdk` gets the answer from the published table (`evMethodRoutesIn`) — but the
-- stampers still write through `Ref`s (every goal destination is an `EvDest` over
-- one), so the cells live here, minted with the node (`mintMethodCell`) and read
-- back by `cellEntriesFrom` when the table is published.  It owns five cells:
-- the interface identity the occurrence resolved to, the selected denotation's
-- pre-use arrow arity, the dispatch route, the selected impl's `requires` dicts,
-- and the method's own `=>` dicts.
-- Two channels carry one fact: inside `compiler/types/typecheck.mdk` a reader dereferences the live
-- cell, outside it reads the published snapshot, and "no cell is written after the
-- last publish" is a discipline of the drain's schedule, not a type.  The mutable
-- half is what the target's evidence-bindings step retires; until then it is the
-- solver's working store and nothing else may write it.
public export data EvCell = EvCell {
  ecId : EvId,
  -- the `ifaceWordOf` word of the interface whose method this occurrence denotes;
  -- `""` while undecided and for an occurrence that denotes a standalone
  ecIface : Ref String,
  ecArity : Ref (Option Int),
  ecTag : Ref Route,
  ecImpl : Ref (List Route),
  ecMeth : Ref (List Route),
  -- the occurrence's span and spelling, written when it is inferred, for the
  -- completeness judgment's diagnostic (`judgeEvidence`); `None` and `""` for a
  -- node no inference reached
  ecLoc : Ref (Option Loc),
  ecName : Ref String,
  -- what the stampers built below the top level of the three routes, noted by every
  -- goal that writes them (`Obligation.oInner`)
  ecInner : Ref Inner,
}

-- The solver's working cell for one site node, keyed by the `EvId` the mark pass
-- minted into it (`mintOpSite`).  The writers obtain the same `Ref` the node
-- carried before it carried an id; `cellEntriesFrom` reads each back into the
-- published table, under the node's id, for the readers in `types/route_key.mdk`.
public export data SiteCell =
  -- an operator or wide literal: its dispatch route, and the operator's token as its
  -- `OpPlace` has it, `noDeclLoc` for a literal
  | OpSite (Ref Route) Loc
  -- a numeric literal: its defaulted float and its `fromInt` route
  | LitSite (Ref (Option Float)) (Ref Route)
  -- a field access or record update: its resolved record head
  | HeadSite (Ref String)
# DESUGAR
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodPredicateTemplate" true) (mem "PredicateSlot" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplRow" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "Route" true) (mem "EvId" true) (mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true) (mem "SolverOutcome" true) (mem "Wanted" true))))
(DData Public "ObligationSite" () ((variant "ObligationSite" (ConNamed (field "osLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "osBody" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "osFn" (TyCon "String")) (field "osCovering" (TyCon "Bool")) (field "osPlainPart" (TyCon "Bool"))))) ())
(DData Public "SiteKind" () ((variant "SKReturn" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono"))) (variant "SKAdmittedReturn" (ConPos (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono"))) (variant "SKExactReturn" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "MethodReturnRequest"))) (variant "SKNumReturn" (ConPos (TyCon "ClassPredicate") (TyCon "Mono"))) (variant "SKArg" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "SKOp" (ConPos)) (variant "SKPredicateOp" (ConPos (TyCon "ClassPredicate")))) ())
(DData Public "PendingEntry" () ((variant "PendingEntry" (ConNamed (field "peName" (TyCon "String")) (field "peRoute" (TyApp (TyCon "Ref") (TyCon "Route"))) (field "peMono" (TyCon "Mono")) (field "peKind" (TyCon "SiteKind")) (field "peLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "peScope" (TyCon "ScopeId")) (field "peEv" (TyCon "EvId"))))) ())
(DData Public "GoalKind" () ((variant "GKReturnSite" (ConPos)) (variant "GKArgStamp" (ConPos)) (variant "GKBinopSite" (ConPos)) (variant "GKUnopSite" (ConPos)) (variant "GKArithSite" (ConPos)) (variant "GKDictApp" (ConPos)) (variant "GKMethodDict" (ConPos)) (variant "GKRecDictApp" (ConPos))) ())
(DData Public "EvDest" () ((variant "EvRoute" (ConPos (TyApp (TyCon "Ref") (TyCon "Route")))) (variant "EvRoutes" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "GoalPayload" () ((variant "GPSite" (ConPos (TyCon "String") (TyCon "Mono") (TyCon "SiteKind"))) (variant "GPArith" (ConPos (TyCon "Mono"))) (variant "GPDictApp" (ConPos (TyCon "PendingDictApp"))) (variant "GPMethodDict" (ConPos (TyCon "PendingMethodDict"))) (variant "GPRecDictApp" (ConPos (TyCon "RecDictApp")))) ())
(DData Public "Obligation" () ((variant "Obligation" (ConNamed (field "oKind" (TyCon "GoalKind")) (field "oDest" (TyCon "EvDest")) (field "oEv" (TyCon "EvId")) (field "oNode" (TyCon "EvId")) (field "oLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "oScope" (TyCon "ScopeId")) (field "oPayload" (TyCon "GoalPayload")) (field "oInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "MethodInstantiationSubst" () ((variant "MethodInstantiationSubst" (ConNamed (field "misTypeSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (field "misEffectSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "misAuthSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))))))) ())
(DData Public "MethodTrackedInstantiation" () ((variant "MethodTrackedInstantiation" (ConNamed (field "mtiBody" (TyCon "Mono")) (field "mtiForce" (TyCon "EffRow")) (field "mtiResidual" (TyApp (TyCon "List") (TyCon "AuthResidual"))) (field "mtiSubstitution" (TyCon "MethodInstantiationSubst"))))) ())
(DData Public "MethodReturnResolution" () ((variant "MethodReturnResolution" (ConNamed (field "mrrWanted" (TyCon "Wanted")) (field "mrrOutcome" (TyCon "SolverOutcome")) (field "mrrSelectedRow" (TyApp (TyCon "Option") (TyCon "ImplRow")))))) ())
(DData Public "MethodReturnRequest" () ((variant "MethodReturnRequest" (ConNamed (field "mrrIface" (TyCon "IfaceRef")) (field "mrrName" (TyCon "String")) (field "mrrTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "mrrType" (TyCon "Ty")) (field "mrrOccurrence" (TyCon "Mono")) (field "mrrEnclosing" (TyCon "String")) (field "mrrLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mrrScope" (TyCon "ScopeId")) (field "mrrGoalEv" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mrrQualifiedBody" (TyCon "Mono")) (field "mrrPredicateTemplate" (TyCon "MethodPredicateTemplate")) (field "mrrOmitted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mrrResolution" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MethodReturnResolution"))))))) ())
(DData Public "Predicate" () ((variant "Predicate" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "args" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "Provenance" () ((variant "POperator" (ConPos)) (variant "PNumLit" (ConPos)) (variant "PMethodOcc" (ConPos)) (variant "PCallSlot" (ConPos)) (variant "PSchemeReinst" (ConPos)) (variant "PMethodLevel" (ConPos))) ())
(DData Public "OblProjection" () ((variant "OpProjected" (ConPos)) (variant "OpMethodOcc" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "OpExactReturn" (ConPos (TyCon "MethodReturnRequest"))) (variant "OpNumLit" (ConPos (TyCon "Mono")))) ())
(DData Public "UObligation" () ((variant "UObligation" (ConNamed (field "pred" (TyCon "Predicate")) (field "originId" (TyCon "Int")) (field "prov" (TyCon "Provenance")) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "uoScope" (TyCon "ScopeId")) (field "oblProj" (TyCon "OblProjection"))))) ())
(DData Public "PendingDictApp" () ((variant "PendingDictApp" (ConNamed (field "pdaRoutesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "pdaEv" (TyCon "EvId")) (field "pdaMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "pdaIfaces" (TyApp (TyCon "List") (TyCon "IfaceRef"))) (field "pdaArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))) (field "pdaLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "pdaAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "pdaScope" (TyCon "ScopeId")) (field "pdaCallee" (TyCon "String")) (field "pdaOccurrence" (TyCon "Mono"))))) ())
(DData Public "PendingMethodDict" () ((variant "PendingMethodDict" (ConNamed (field "pmdRoutesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "pmdEv" (TyCon "EvId")) (field "pmdSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "pmdScope" (TyCon "ScopeId")) (field "pmdInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "RecDictApp" () ((variant "RecDictApp" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "String") (TyCon "String") (TyCon "Mono") (TyCon "ScopeId") (TyCon "EvId")))) ())
(DData Public "EvCell" () ((variant "EvCell" (ConNamed (field "ecId" (TyCon "EvId")) (field "ecIface" (TyApp (TyCon "Ref") (TyCon "String"))) (field "ecArity" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (field "ecTag" (TyApp (TyCon "Ref") (TyCon "Route"))) (field "ecImpl" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "ecMeth" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "ecLoc" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Loc")))) (field "ecName" (TyApp (TyCon "Ref") (TyCon "String"))) (field "ecInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "SiteCell" () ((variant "OpSite" (ConPos (TyApp (TyCon "Ref") (TyCon "Route")) (TyCon "Loc"))) (variant "LitSite" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyApp (TyCon "Ref") (TyCon "Route")))) (variant "HeadSite" (ConPos (TyApp (TyCon "Ref") (TyCon "String"))))) ())
# MARK
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodPredicateTemplate" true) (mem "PredicateSlot" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplRow" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "Route" true) (mem "EvId" true) (mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true) (mem "SolverOutcome" true) (mem "Wanted" true))))
(DData Public "ObligationSite" () ((variant "ObligationSite" (ConNamed (field "osLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "osBody" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "osFn" (TyCon "String")) (field "osCovering" (TyCon "Bool")) (field "osPlainPart" (TyCon "Bool"))))) ())
(DData Public "SiteKind" () ((variant "SKReturn" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono"))) (variant "SKAdmittedReturn" (ConPos (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono"))) (variant "SKExactReturn" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "MethodReturnRequest"))) (variant "SKNumReturn" (ConPos (TyCon "ClassPredicate") (TyCon "Mono"))) (variant "SKArg" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "SKOp" (ConPos)) (variant "SKPredicateOp" (ConPos (TyCon "ClassPredicate")))) ())
(DData Public "PendingEntry" () ((variant "PendingEntry" (ConNamed (field "peName" (TyCon "String")) (field "peRoute" (TyApp (TyCon "Ref") (TyCon "Route"))) (field "peMono" (TyCon "Mono")) (field "peKind" (TyCon "SiteKind")) (field "peLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "peScope" (TyCon "ScopeId")) (field "peEv" (TyCon "EvId"))))) ())
(DData Public "GoalKind" () ((variant "GKReturnSite" (ConPos)) (variant "GKArgStamp" (ConPos)) (variant "GKBinopSite" (ConPos)) (variant "GKUnopSite" (ConPos)) (variant "GKArithSite" (ConPos)) (variant "GKDictApp" (ConPos)) (variant "GKMethodDict" (ConPos)) (variant "GKRecDictApp" (ConPos))) ())
(DData Public "EvDest" () ((variant "EvRoute" (ConPos (TyApp (TyCon "Ref") (TyCon "Route")))) (variant "EvRoutes" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "GoalPayload" () ((variant "GPSite" (ConPos (TyCon "String") (TyCon "Mono") (TyCon "SiteKind"))) (variant "GPArith" (ConPos (TyCon "Mono"))) (variant "GPDictApp" (ConPos (TyCon "PendingDictApp"))) (variant "GPMethodDict" (ConPos (TyCon "PendingMethodDict"))) (variant "GPRecDictApp" (ConPos (TyCon "RecDictApp")))) ())
(DData Public "Obligation" () ((variant "Obligation" (ConNamed (field "oKind" (TyCon "GoalKind")) (field "oDest" (TyCon "EvDest")) (field "oEv" (TyCon "EvId")) (field "oNode" (TyCon "EvId")) (field "oLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "oScope" (TyCon "ScopeId")) (field "oPayload" (TyCon "GoalPayload")) (field "oInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "MethodInstantiationSubst" () ((variant "MethodInstantiationSubst" (ConNamed (field "misTypeSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono")))) (field "misEffectSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "misAuthSubst" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))))))) ())
(DData Public "MethodTrackedInstantiation" () ((variant "MethodTrackedInstantiation" (ConNamed (field "mtiBody" (TyCon "Mono")) (field "mtiForce" (TyCon "EffRow")) (field "mtiResidual" (TyApp (TyCon "List") (TyCon "AuthResidual"))) (field "mtiSubstitution" (TyCon "MethodInstantiationSubst"))))) ())
(DData Public "MethodReturnResolution" () ((variant "MethodReturnResolution" (ConNamed (field "mrrWanted" (TyCon "Wanted")) (field "mrrOutcome" (TyCon "SolverOutcome")) (field "mrrSelectedRow" (TyApp (TyCon "Option") (TyCon "ImplRow")))))) ())
(DData Public "MethodReturnRequest" () ((variant "MethodReturnRequest" (ConNamed (field "mrrIface" (TyCon "IfaceRef")) (field "mrrName" (TyCon "String")) (field "mrrTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "mrrType" (TyCon "Ty")) (field "mrrOccurrence" (TyCon "Mono")) (field "mrrEnclosing" (TyCon "String")) (field "mrrLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mrrScope" (TyCon "ScopeId")) (field "mrrGoalEv" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mrrQualifiedBody" (TyCon "Mono")) (field "mrrPredicateTemplate" (TyCon "MethodPredicateTemplate")) (field "mrrOmitted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "mrrResolution" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "MethodReturnResolution"))))))) ())
(DData Public "Predicate" () ((variant "Predicate" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "args" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "Provenance" () ((variant "POperator" (ConPos)) (variant "PNumLit" (ConPos)) (variant "PMethodOcc" (ConPos)) (variant "PCallSlot" (ConPos)) (variant "PSchemeReinst" (ConPos)) (variant "PMethodLevel" (ConPos))) ())
(DData Public "OblProjection" () ((variant "OpProjected" (ConPos)) (variant "OpMethodOcc" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "OpExactReturn" (ConPos (TyCon "MethodReturnRequest"))) (variant "OpNumLit" (ConPos (TyCon "Mono")))) ())
(DData Public "UObligation" () ((variant "UObligation" (ConNamed (field "pred" (TyCon "Predicate")) (field "originId" (TyCon "Int")) (field "prov" (TyCon "Provenance")) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "uoScope" (TyCon "ScopeId")) (field "oblProj" (TyCon "OblProjection"))))) ())
(DData Public "PendingDictApp" () ((variant "PendingDictApp" (ConNamed (field "pdaRoutesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "pdaEv" (TyCon "EvId")) (field "pdaMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "pdaIfaces" (TyApp (TyCon "List") (TyCon "IfaceRef"))) (field "pdaArgVecs" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))) (field "pdaLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "pdaAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "pdaScope" (TyCon "ScopeId")) (field "pdaCallee" (TyCon "String")) (field "pdaOccurrence" (TyCon "Mono"))))) ())
(DData Public "PendingMethodDict" () ((variant "PendingMethodDict" (ConNamed (field "pmdRoutesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "pmdEv" (TyCon "EvId")) (field "pmdSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "pmdScope" (TyCon "ScopeId")) (field "pmdInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "RecDictApp" () ((variant "RecDictApp" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "String") (TyCon "String") (TyCon "Mono") (TyCon "ScopeId") (TyCon "EvId")))) ())
(DData Public "EvCell" () ((variant "EvCell" (ConNamed (field "ecId" (TyCon "EvId")) (field "ecIface" (TyApp (TyCon "Ref") (TyCon "String"))) (field "ecArity" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Int")))) (field "ecTag" (TyApp (TyCon "Ref") (TyCon "Route"))) (field "ecImpl" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "ecMeth" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Route")))) (field "ecLoc" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Loc")))) (field "ecName" (TyApp (TyCon "Ref") (TyCon "String"))) (field "ecInner" (TyApp (TyCon "Ref") (TyCon "Inner")))))) ())
(DData Public "SiteCell" () ((variant "OpSite" (ConPos (TyApp (TyCon "Ref") (TyCon "Route")) (TyCon "Loc"))) (variant "LitSite" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Float"))) (TyApp (TyCon "Ref") (TyCon "Route")))) (variant "HeadSite" (ConPos (TyApp (TyCon "Ref") (TyCon "String"))))) ())
