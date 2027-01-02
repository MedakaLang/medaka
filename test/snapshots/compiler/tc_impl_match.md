# META
source_lines=104
stages=DESUGAR,MARK
# SOURCE
-- tc_impl_match: the state of matching one impl head against another: the impl as the
-- coherence scan reads it, the scan's worklists, and the steps of a match.  Data only: the
-- matcher is `tc_mono`'s, the scan `tc_global`'s.
--
-- Closure rule: this module imports no other `tc_*` module.

import frontend.ast.{Loc(..)}
import types.repr.{IfaceRef(..), Mono(..)}
import support.ordmap.{OrdMap}

-- a user impl, reduced to what coherence needs: iface + head-arg monos (fresh
-- vars).
-- CohImpl iface head-tys ownerModuleId headLoc.  The 3rd field is the id of the
-- module that PHYSICALLY declares this impl, which names BOTH modules in a cross-module conflict.  The 4th is the span of
-- the impl's head type constructor (#414), so a conflict can point AT an impl instead
-- of fabricating a file-start caret; `None` for a synthesized impl with no source
-- span (e.g. desugar's `deriving` lowering, which builds `tyConUnresolved tyName None`).
--
-- The 1st field is an `IfaceRef` — the interface's SPELLING plus its
-- I4 identity — not a bare `String`.  It was a bare `String` compared with
-- `if1 == if2` until this unit, which is why two UNRELATED modules that each
-- declared their own interface spelled `Same` and each impl'd it at a shared head
-- were reported as conflicting (#1438's coherence reach; the false reject is
-- pinned, pre-fix, at `test/must_fail_fixtures/1438-*`).  See `ieRowIfaceMatches` for
-- WHICH identity predicate is correct here and why the other one is a severity
-- increase.
public export data CohImpl = CohImpl IfaceRef (List Mono) String (Option Loc)

-- ── shared one-sided matcher core ────────────────────────────────
-- cohSubsumes (Mono-space), tySubsumes (AST-space) and matchTyMono (AST head-
-- pattern vs Mono) are the SAME one-sided, consistency-enforcing structural match
-- in three node spaces: only the GENERAL side's vars bind, a var bound twice must
-- be CONSISTENT (its two specific bindings structurally equal), and effect rows
-- are ignored for coherence/ranking (§7's single-meaning law).  Impl-goal
-- matching supplies matchEqMono instead, because repeated variables are full
-- typing equations, including rows and authorities.  The frontends differ in (a) how
-- a node is destructured into a var / children / leaf and (b) the specific-side
-- equality used for the consistency check.  [matchOneSided] is that shared core:
-- it walks a worklist of (general, specific) pairs, threads a key→specific subst,
-- and returns it (None on a head-mismatch OR an inconsistent re-bind).  The Bool
-- frontends are `isSome ∘ matchOneSided`; matchTyMono returns the subst itself.
-- Enforcing consistency HERE is what makes matchTyMono a genuine SUBSTITUTION
-- (DICT-SEMANTICS §3 inst): an `xs ++ ys` combine would accept an inconsistent
-- non-linear-head match (e.g. `Get (Box a) a` vs `Get (Box Int) Bool`) and so
-- could false-match and select the wrong impl's requires.  cohOverlap is NOT a
-- frontend of this core — it is two-sided unification (both sides' vars bind), the
-- coherence-overlap check, and stays separate.
--   MVar k   — the general node is a variable keyed [k]; bind/consistency-check it.
--   MKids ps — heads agree; recurse on these (general, specific) child pairs.
--   MOk      — leaf success (matching TCons, or two effect rows).
--   MFail    — head mismatch (no match).
public export data MStep k g s = MVar k | MKids (List (g, s)) | MOk | MFail

-- ── the overlap of two impls, judged where they are declared ──────────────
-- DICT-SEMANTICS §6.1 accepts by the goal: a goal commits to its unique most specific
-- impl.  So two overlapping impls are sorted here by whether a goal could still choose.
--
--   Hard (the first field, T-CONFLICTING-IMPL): the heads are equal up to renaming.  Each
--     is as specific as the other, so §6 C1 refuses them at every goal that both match and
--     no third impl can rank them.  Nothing later would say so, because
--     `findMostSpecificEntry` answers one of the two.  A pair that no goal poses is
--     refused all the same: nothing here knows the goals.
--
--   Soft (the second field, W-INCOMPARABLE-IMPLS): neither head is more specific.  A third
--     impl may be more specific than both and win at the goal, and a goal without one is
--     refused where it stands (`reportAmbiguousOverlap`).  That needs a module whose scope
--     holds both impls: a pair whose two modules do not import each other is hard
--     (DICT-SEMANTICS §8 I5.4, `cohUnrelated`).
--
-- The scan keeps one of each, so that a soft pair found first does not hide a hard one,
-- and stops when it has both (`cohScanDone`).
--
public export data CohScan = CohScan (Option CohFinding) (Option CohFinding)

-- What the scan says of a pair, and where: the later-declared impl of the two, which
-- the message names first.  [cfAt] is a place in the file of the module [cfModule], so
-- a report files the message under that module.
public export data CohFinding = CohFinding {
  cfModule : String,
  cfMessage : String,
  cfAt : Option Loc,
}

-- Which sweep is running, threaded as a value instead of inferred from
-- the module ids, which say nothing about it (`cohSoftInScope`).
-- The whole-graph sweep carries `deReach` (module id to its transitive imports):
-- an incomparable pair is an error there when neither module reaches the other
-- (DICT-SEMANTICS §8 I5.4).
-- Not an `Option`: the per-module sweep is a different sweep, not a missing table.
-- lint-disable-next-line rule-clone-type
public export data CohSweep =
  | CohSweepOwn
  | CohSweepGlobal (OrdMap (OrdMap Unit))

-- W3-inst (DICT-SEMANTICS §3): an impl head's type variables are the instance's
-- quantifiers, and its bodies are checked against them as a signature's body is
-- against its own.  Each head variable's union-find root while it is still a
-- variable; a variable already fixed to a constructed type is absent.  A head
-- variable in an `Effect`-kinded slot is related to a row by the first body
-- that builds or matches the type, and it is still a variable while that row
-- has no atoms and an unbound tail.  The two sorts count their ids separately,
-- so a root carries its sort.
-- lint-disable-next-line rule-clone-type
public export data HeadVarRoot = TypeVarRoot Int | RowVarRoot Int deriving (Eq)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DData Public "CohImpl" () ((variant "CohImpl" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "MStep" ("k" "g" "s") ((variant "MVar" (ConPos (TyVar "k"))) (variant "MKids" (ConPos (TyApp (TyCon "List") (TyTuple (TyVar "g") (TyVar "s"))))) (variant "MOk" (ConPos)) (variant "MFail" (ConPos))) ())
(DData Public "CohScan" () ((variant "CohScan" (ConPos (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyApp (TyCon "Option") (TyCon "CohFinding"))))) ())
(DData Public "CohFinding" () ((variant "CohFinding" (ConNamed (field "cfModule" (TyCon "String")) (field "cfMessage" (TyCon "String")) (field "cfAt" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "CohSweep" () ((variant "CohSweepOwn" (ConPos)) (variant "CohSweepGlobal" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DData Public "HeadVarRoot" () ((variant "TypeVarRoot" (ConPos (TyCon "Int"))) (variant "RowVarRoot" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "HeadVarRoot")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TypeVarRoot" (PVar "$der$a0")) (PCon "TypeVarRoot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "RowVarRoot" (PVar "$der$a0")) (PCon "RowVarRoot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DData Public "CohImpl" () ((variant "CohImpl" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "MStep" ("k" "g" "s") ((variant "MVar" (ConPos (TyVar "k"))) (variant "MKids" (ConPos (TyApp (TyCon "List") (TyTuple (TyVar "g") (TyVar "s"))))) (variant "MOk" (ConPos)) (variant "MFail" (ConPos))) ())
(DData Public "CohScan" () ((variant "CohScan" (ConPos (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyApp (TyCon "Option") (TyCon "CohFinding"))))) ())
(DData Public "CohFinding" () ((variant "CohFinding" (ConNamed (field "cfModule" (TyCon "String")) (field "cfMessage" (TyCon "String")) (field "cfAt" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "CohSweep" () ((variant "CohSweepOwn" (ConPos)) (variant "CohSweepGlobal" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DData Public "HeadVarRoot" () ((variant "TypeVarRoot" (ConPos (TyCon "Int"))) (variant "RowVarRoot" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "HeadVarRoot")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TypeVarRoot" (PVar "$der$a0")) (PCon "TypeVarRoot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "RowVarRoot" (PVar "$der$a0")) (PCon "RowVarRoot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
