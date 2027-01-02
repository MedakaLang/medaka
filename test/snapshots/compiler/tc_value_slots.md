# META
source_lines=262
stages=DESUGAR,MARK
# SOURCE
-- A value meets the slot it is stored in: an argument its parameter, a body its declared
-- result, a member its container, a part of a new value the part the declared type names.  A
-- slot that writes a bound holds the value to it.
--
-- Spec: EFFECTS section 2.3 and 4.1.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_effects.{argumentAuthority}
import types.tc_unify.{joinDyn, unifyIn}
import types.tc_joins.{joinValueTypes}
import types.tc_held.{JoinContext(..)}
import types.tc_expr_shape.{valueSpanLoc}
import types.tc_types.{ArgumentRead(..), DynCtx(..), TcEnv(..), ModuleCtx}
import types.tc_diag.{erredDuring}
import types.tc_infer_records.{fieldTypeOf}
import types.tc_grants.{recordValueFileBound}
import types.tc_unify_into.{
  unknownAtSlot, OperandOrder(..), unifyInto, unifyIntoOrd, wantSlotAuthority
}
import types.tc_groups.{exprLoc}
import types.tc_state.{dynAtIfSome, envAtIfSome}
import types.tc_mono.{
  headTyconNameMono, monoHasQualifier, spineHeadsClash, tyvarId,
  monoHasArrowInSlot, atSlots, slotFor, typesClash
}
import types.tc_vars.{freshVar}
import frontend.ast.{Expr(..), Loc(..)}
import support.util.{isEmptyL}
import list.{partition}
import types.repr.{Mono(..), normalize}
import types.effect_authority.{
  authDomainTop,
}

-- A composition passes its first function's result on with no expression of
-- its own, so the first function is recorded as one whose result is stored at
-- [slot] (EFFECTS-SEMANTICS §2.3).  Its own arrow is not a slot here.
export
resultStoredAt : TcEnv -> Expr -> Mono -> Mono -> Unit
resultStoredAt env first firstType slot = match normalize firstType
  TFun dom row _ =>
    recordValueFileBound env.teDyn.dcModule first (TFun dom row slot) firstType
  _ => ()

-- The head of a cons is stored at the element type of the list it makes.
export
storedAtHead : TcEnv -> Expr -> Mono -> Mono -> Unit
storedAtHead env headExpr headType list = match normalize list
  TApp _ elem => storedAt env [(headExpr, headType)] elem
  _ => ()

-- ── A new value meets a declared qualifier (EFFECTS-SEMANTICS §4.1) ───────
-- A list, a tuple and an application build a value nothing else holds yet, so
-- the declared type chooses the type each part is stored at
-- before the parts are inferred, and each part then flows into its slot as an
-- argument flows into a parameter: a literal under `List (String @"a/*")` is
-- held to the bound by its own text.  Inferred parts first, the literal is a
-- plain `String` by the time the declared type is met, and a plain `String`
-- reaches the whole domain.
--
-- [built] is the type the new value has with its parts' types still open.  It
-- takes [expected]'s arguments only when [expected] has a slot a part meets
-- as a subtype (`givesSlots`) and the two have one head; any other pair keeps
-- the plain order, and the caller's own check reports a mismatch as it always
-- did.
export
builtAt : TcEnv -> Mono -> Mono -> Bool
builtAt env built expected =
  if givesSlots expected && meetsBuilt built expected then
    unifyIn env.teDyn built expected
    True
  else
    False

-- Whether a declared type has a slot that a part meets as a subtype and not
-- as the same type: one that writes a bound, or a function, whose row may
-- hold more than the part performs.  Every other declared type is met by
-- parts read first, with one answer either way.
export
givesSlots : Mono -> Bool
givesSlots expected = monoHasQualifier expected || monoHasArrowInSlot expected

-- A part that shows text and has no type for it (a literal, an append) is held
-- to its slot as an argument is to a parameter, and is stored at the slot's
-- type.  A part that has a type already, or none yet, keeps it, and the new
-- value's type flows into the declared one as it does when the parts are read
-- first.
export
partInto : TcEnv -> Expr -> Mono -> Mono -> Mono
partInto env e slot actual = match normalize actual
  TQual _ _ | TVar _ => actual
  _ => checkedInto (inArgumentBuilt env) e slot actual

-- [env] for holding a part to its slot: a mismatch there is inside the
-- argument being built, if one is, and says which parameter that is.
inArgumentBuilt : TcEnv -> TcEnv
inArgumentBuilt env = match env.teDyn.dcBuilding
  Some (callee, domain) => { env |
    teDyn = { env.teDyn |
      dcCallee = callee,
      dcArgument = Some (PartOfArgument domain),
    },
  }
  None => env

-- Whether [res], the type an application builds, can be read against
-- [expected]: the two have one head, [res] is still a parameter, or both are
-- functions whose results can.
export
meetsBuilt : Mono -> Mono -> Bool
meetsBuilt res expected = match (normalize res, normalize expected)
  (TFun _ _ a, TFun _ _ b) => meetsBuilt a b
  _ =>
    (isSome (headTyconNameMono expected) || isApplied expected)
      && not (spineHeadsClash res expected)

-- A type applied to an argument, whatever its head: `f a` with `f` still open.
isApplied : Mono -> Bool
isApplied t = match normalize t
  TApp _ _ => True
  _ => False

-- [dom], the type of a parameter that is a function, with the type it returns
-- read at what [expected] gives each parameter of the type the application
-- builds (`atSlots`): the lambda passed for it returns a value the application
-- stores there.  A parameter that is itself one of those parameters stays
-- open, so the lambda keeps parameters of its own and joins a named function
-- stored beside it.
export
returningAtSlots : Option Mono -> Mono -> Mono -> Mono
returningAtSlots None _ dom = dom
returningAtSlots (Some res) expected dom = match normalize dom
  TFun a row b => TFun a row (returning b)
  _ => dom
  where
    returning t = match normalize t
      TFun a row b => TFun a row (returning b)
      other => atSlots res expected other

-- The type [expected] gives a constructor's parameter [dom], when [dom] is
-- still one of the parameters of the type the constructor builds.
export
parameterSlot : Mono -> Option Mono -> Mono -> Option Mono
parameterSlot dom built expected = match (normalize dom, built)
  (TVar cell, Some res) => slotFor (tyvarId cell) res expected
  _ => None

-- the function's first parameter type (the lambda's expected type), or a fresh
-- var when `ft` is not yet a concrete arrow (then nothing is pushed; the trailing
-- `unify ft (TFun xt …)` reconciles).
export
funDomain : ModuleCtx -> Mono -> Mono
funDomain _mctx (TFun a _ _) = a
funDomain mctx _ = freshVar mctx ()

-- The argument flows into the callee's domain.  A qualified domain also
-- receives the argument's abstraction as a lower bound of its authority: this
-- is the one route by which an argument determines an effect's parameter,
-- whatever the callee's name, position or implementation.
export
argumentInto : TcEnv -> Option Expr -> Mono -> Mono -> Unit
argumentInto env arg dom xt = argumentIntoOrd SlotFirst env arg dom xt

-- [order] is only the operand order a plain type mismatch names the two
-- sides in: a call argument names the slot first, a supplied record field the
-- value first, as their `unify`s did.
export
argumentIntoOrd : OperandOrder -> TcEnv -> Option Expr -> Mono -> Mono -> Unit
argumentIntoOrd order env arg dom xt =
  match arg
    Some e => recordValueFileBound env.teDyn.dcModule e dom xt
    None => ()
  match normalize dom
    TQual d q =>
      unknownAtSlot env.teDyn xt d q
      -- A value of another type is reported as that, and has no authority to
      -- hold to the slot's.
      let (mistyped, _) = erredDuring env.teDyn.dcModule (_ =>
        unifyIntoOrd env.teDyn order True d xt)
      if not mistyped then
        wantSlotAuthority
          env.teDyn.dcModule
          xt
          (argumentAuthority
            (fieldTypeOf env.teDyn)
            env
            (authDomainTop q)
            arg
            xt)
          q
    _ => unifyIntoOrd env.teDyn order True dom xt

-- The same judgment for an expression that flows into a declared type rather
-- than a parameter: a signed body into its result, a lambda or method body into
-- the arrow it is checked against. A qualified declared type bounds the
-- expression's abstraction, and the expression then has the declared type, so
-- every use reads the declared qualifier. Any other declared type is left to
-- the caller's own directed check, and [actual] is returned unchanged.
export
checkedInto : TcEnv -> Expr -> Mono -> Mono -> Mono
checkedInto env e expected actual =
  recordValueFileBound env.teDyn.dcModule e expected actual
  match normalize expected
    TQual _ _ =>
      argumentInto (envAtIfSome (exprLoc e) env) (Some e) expected actual
      expected
    _ => actual

-- `checkedInto` for the value a signed clause returns.  One that cannot be of the type
-- declared is reported as it stands, before the clauses' values are joined and the join
-- meets the signature, where any of them could be blamed for it.
export
returnedInto : TcEnv -> Expr -> Mono -> Mono -> Mono
returnedInto env e expected actual
  | isNone env.teDyn.dcDo && typesClash expected actual =
    refuseReturned (dynAtIfSome (valueSpanLoc e) env.teDyn) expected actual
    expected
  | otherwise = checkedInto env e expected actual

-- `joinValueTypes` for the alternatives of an expression whose value flows into a place of
-- type [declared], where that is known.  An alternative that cannot be of that type is
-- reported as it stands, and the others are joined without it.  Alternatives that are all
-- of one other type are joined, and the place refuses that type once.  Inside a do-chain
-- the chain's own report stands for every alternative.
export
joinDeclared : DynCtx ->
  JoinContext ->
  Option Mono ->
  List (Option Loc, Mono) ->
  Mono
joinDeclared dyn context (Some expected) values
  | isNone dyn.dcDo && not (ofAnotherType expected (map snd values)) =
    let (apart, rest) =
      partition ((_, value) => typesClash expected value) values
    each
      ((loc, value) =>
        refuseReturned (joinDyn dyn context loc expected value) expected value)
      apart
    if isEmptyL rest then expected else joinValueTypes dyn context rest
joinDeclared dyn context _ values = joinValueTypes dyn context values

ofAnotherType : Mono -> List Mono -> Bool
ofAnotherType _ [] = False
ofAnotherType expected (value :: values) =
  typesClash expected value && not (any (typesClash value) values)

refuseReturned : DynCtx -> Mono -> Mono -> Unit
refuseReturned dyn expected actual =
  unifyInto
    { dyn | dcArgument = Some (ReturnedValue expected actual) }
    True
    expected
    actual

-- Each of [members] is used at [elem], the type a container's members or a branch's
-- values are joined at (EFFECTS-SEMANTICS §2.3).
export
storedAt : TcEnv -> List (Expr, Mono) -> Mono -> Unit
storedAt env members elem =
  each ((e, ty) => recordValueFileBound env.teDyn.dcModule e elem ty) members
# DESUGAR
(DUse false (UseGroup ("types" "tc_effects") ((mem "argumentAuthority" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "joinDyn" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_joins") ((mem "joinValueTypes" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "valueSpanLoc" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ArgumentRead" true) (mem "DynCtx" true) (mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "fieldTypeOf" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "recordValueFileBound" false))))
(DUse false (UseGroup ("types" "tc_unify_into") ((mem "unknownAtSlot" false) (mem "OperandOrder" true) (mem "unifyInto" false) (mem "unifyIntoOrd" false) (mem "wantSlotAuthority" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "envAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconNameMono" false) (mem "monoHasQualifier" false) (mem "spineHeadsClash" false) (mem "tyvarId" false) (mem "monoHasArrowInSlot" false) (mem "atSlots" false) (mem "slotFor" false) (mem "typesClash" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Loc" true))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authDomainTop" false))))
(DTypeSig true "resultStoredAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "resultStoredAt" ((PVar "env") (PVar "first") (PVar "firstType") (PVar "slot")) (EMatch (EApp (EVar "normalize") (EVar "firstType")) (arm (PCon "TFun" (PVar "dom") (PVar "row") PWild) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "first")) (EApp (EApp (EApp (EVar "TFun") (EVar "dom")) (EVar "row")) (EVar "slot"))) (EVar "firstType"))) (arm PWild () (ELit LUnit))))
(DTypeSig true "storedAtHead" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "storedAtHead" ((PVar "env") (PVar "headExpr") (PVar "headType") (PVar "list")) (EMatch (EApp (EVar "normalize") (EVar "list")) (arm (PCon "TApp" PWild (PVar "elem")) () (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (ETuple (EVar "headExpr") (EVar "headType")))) (EVar "elem"))) (arm PWild () (ELit LUnit))))
(DTypeSig true "builtAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "builtAt" ((PVar "env") (PVar "built") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "givesSlots") (EVar "expected")) (EApp (EApp (EVar "meetsBuilt") (EVar "built")) (EVar "expected"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "built")) (EVar "expected"))) (DoExpr (EVar "True"))) (EVar "False")))
(DTypeSig true "givesSlots" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "givesSlots" ((PVar "expected")) (EBinOp "||" (EApp (EVar "monoHasQualifier") (EVar "expected")) (EApp (EVar "monoHasArrowInSlot") (EVar "expected"))))
(DTypeSig true "partInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "partInto" ((PVar "env") (PVar "e") (PVar "slot") (PVar "actual")) (EMatch (EApp (EVar "normalize") (EVar "actual")) (arm (POr (PCon "TQual" PWild PWild) (PCon "TVar" PWild)) () (EVar "actual")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "checkedInto") (EApp (EVar "inArgumentBuilt") (EVar "env"))) (EVar "e")) (EVar "slot")) (EVar "actual")))))
(DTypeSig false "inArgumentBuilt" (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))
(DFunDef false "inArgumentBuilt" ((PVar "env")) (EMatch (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcBuilding") (arm (PCon "Some" (PTuple (PVar "callee") (PVar "domain"))) () (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcCallee" (EVar "callee")) (fa "dcArgument" (EApp (EVar "Some") (EApp (EVar "PartOfArgument") (EVar "domain")))))))))) (arm (PCon "None") () (EVar "env"))))
(DTypeSig true "meetsBuilt" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "meetsBuilt" ((PVar "res") (PVar "expected")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "res")) (EApp (EVar "normalize") (EVar "expected"))) (arm (PTuple (PCon "TFun" PWild PWild (PVar "a")) (PCon "TFun" PWild PWild (PVar "b"))) () (EApp (EApp (EVar "meetsBuilt") (EVar "a")) (EVar "b"))) (arm PWild () (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "headTyconNameMono") (EVar "expected"))) (EApp (EVar "isApplied") (EVar "expected"))) (EApp (EVar "not") (EApp (EApp (EVar "spineHeadsClash") (EVar "res")) (EVar "expected")))))))
(DTypeSig false "isApplied" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isApplied" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "returningAtSlots" (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "returningAtSlots" ((PCon "None") PWild (PVar "dom")) (EVar "dom"))
(DFunDef false "returningAtSlots" ((PCon "Some" (PVar "res")) (PVar "expected") (PVar "dom")) (ELetGroup ((lgb "returning" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EVar "row")) (EApp (EVar "returning") (EVar "b")))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "other"))))))) (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EVar "row")) (EApp (EVar "returning") (EVar "b")))) (arm PWild () (EVar "dom")))))
(DTypeSig true "parameterSlot" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "parameterSlot" ((PVar "dom") (PVar "built") (PVar "expected")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "dom")) (EVar "built")) (arm (PTuple (PCon "TVar" (PVar "cell")) (PCon "Some" (PVar "res"))) () (EApp (EApp (EApp (EVar "slotFor") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "res")) (EVar "expected"))) (arm PWild () (EVar "None"))))
(DTypeSig true "funDomain" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "funDomain" ((PVar "_mctx") (PCon "TFun" (PVar "a") PWild PWild)) (EVar "a"))
(DFunDef false "funDomain" ((PVar "mctx") PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))
(DTypeSig true "argumentInto" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "argumentInto" ((PVar "env") (PVar "arg") (PVar "dom") (PVar "xt")) (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "SlotFirst")) (EVar "env")) (EVar "arg")) (EVar "dom")) (EVar "xt")))
(DTypeSig true "argumentIntoOrd" (TyFun (TyCon "OperandOrder") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "argumentIntoOrd" ((PVar "order") (PVar "env") (PVar "arg") (PVar "dom") (PVar "xt")) (EBlock (DoExpr (EMatch (EVar "arg") (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "dom")) (EVar "xt"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TQual" (PVar "d") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unknownAtSlot") (EFieldAccess (EVar "env") "teDyn")) (EVar "xt")) (EVar "d")) (EVar "q"))) (DoLet false false (PTuple (PVar "mistyped") PWild) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "order")) (EVar "True")) (EVar "d")) (EVar "xt"))))) (DoExpr (EIf (EApp (EVar "not") (EVar "mistyped")) (EApp (EApp (EApp (EApp (EVar "wantSlotAuthority") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "xt")) (EApp (EApp (EApp (EApp (EApp (EVar "argumentAuthority") (EApp (EVar "fieldTypeOf") (EFieldAccess (EVar "env") "teDyn"))) (EVar "env")) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "arg")) (EVar "xt"))) (EVar "q")) (ELit LUnit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "order")) (EVar "True")) (EVar "dom")) (EVar "xt")))))))
(DTypeSig true "checkedInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "checkedInto" ((PVar "env") (PVar "e") (PVar "expected") (PVar "actual")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "expected")) (EVar "actual"))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "expected")) (arm (PCon "TQual" PWild PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "e"))) (EVar "env"))) (EApp (EVar "Some") (EVar "e"))) (EVar "expected")) (EVar "actual"))) (DoExpr (EVar "expected")))) (arm PWild () (EVar "actual"))))))
(DTypeSig true "returnedInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "returnedInto" ((PVar "env") (PVar "e") (PVar "expected") (PVar "actual")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcDo")) (EApp (EApp (EVar "typesClash") (EVar "expected")) (EVar "actual"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refuseReturned") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "valueSpanLoc") (EVar "e"))) (EFieldAccess (EVar "env") "teDyn"))) (EVar "expected")) (EVar "actual"))) (DoExpr (EVar "expected"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "checkedInto") (EVar "env")) (EVar "e")) (EVar "expected")) (EVar "actual")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "joinDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Mono"))))))
(DFunDef false "joinDeclared" ((PVar "dyn") (PVar "context") (PCon "Some" (PVar "expected")) (PVar "values")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "dyn") "dcDo")) (EApp (EVar "not") (EApp (EApp (EVar "ofAnotherType") (EVar "expected")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "values"))))) (EBlock (DoLet false false (PTuple (PVar "apart") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "value"))) (EApp (EApp (EVar "typesClash") (EVar "expected")) (EVar "value")))) (EVar "values"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EApp (EVar "refuseReturned") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "dyn")) (EVar "context")) (EVar "loc")) (EVar "expected")) (EVar "value"))) (EVar "expected")) (EVar "value")))) (EVar "apart"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EVar "expected") (EApp (EApp (EApp (EVar "joinValueTypes") (EVar "dyn")) (EVar "context")) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "joinDeclared" ((PVar "dyn") (PVar "context") PWild (PVar "values")) (EApp (EApp (EApp (EVar "joinValueTypes") (EVar "dyn")) (EVar "context")) (EVar "values")))
(DTypeSig false "ofAnotherType" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "ofAnotherType" (PWild (PList)) (EVar "False"))
(DFunDef false "ofAnotherType" ((PVar "expected") (PCons (PVar "value") (PVar "values"))) (EBinOp "&&" (EApp (EApp (EVar "typesClash") (EVar "expected")) (EVar "value")) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "typesClash") (EVar "value"))) (EVar "values")))))
(DTypeSig false "refuseReturned" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "refuseReturned" ((PVar "dyn") (PVar "expected") (PVar "actual")) (EApp (EApp (EApp (EApp (EVar "unifyInto") (ERecordUpdate (EVar "dyn") ((fa "dcArgument" (EApp (EVar "Some") (EApp (EApp (EVar "ReturnedValue") (EVar "expected")) (EVar "actual"))))))) (EVar "True")) (EVar "expected")) (EVar "actual")))
(DTypeSig true "storedAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "storedAt" ((PVar "env") (PVar "members") (PVar "elem")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "elem")) (EVar "ty")))) (EVar "members")))
# MARK
(DUse false (UseGroup ("types" "tc_effects") ((mem "argumentAuthority" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "joinDyn" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_joins") ((mem "joinValueTypes" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "valueSpanLoc" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ArgumentRead" true) (mem "DynCtx" true) (mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "fieldTypeOf" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "recordValueFileBound" false))))
(DUse false (UseGroup ("types" "tc_unify_into") ((mem "unknownAtSlot" false) (mem "OperandOrder" true) (mem "unifyInto" false) (mem "unifyIntoOrd" false) (mem "wantSlotAuthority" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "envAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconNameMono" false) (mem "monoHasQualifier" false) (mem "spineHeadsClash" false) (mem "tyvarId" false) (mem "monoHasArrowInSlot" false) (mem "atSlots" false) (mem "slotFor" false) (mem "typesClash" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" true) (mem "Loc" true))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authDomainTop" false))))
(DTypeSig true "resultStoredAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "resultStoredAt" ((PVar "env") (PVar "first") (PVar "firstType") (PVar "slot")) (EMatch (EApp (EVar "normalize") (EVar "firstType")) (arm (PCon "TFun" (PVar "dom") (PVar "row") PWild) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "first")) (EApp (EApp (EApp (EVar "TFun") (EVar "dom")) (EVar "row")) (EVar "slot"))) (EVar "firstType"))) (arm PWild () (ELit LUnit))))
(DTypeSig true "storedAtHead" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "storedAtHead" ((PVar "env") (PVar "headExpr") (PVar "headType") (PVar "list")) (EMatch (EApp (EVar "normalize") (EVar "list")) (arm (PCon "TApp" PWild (PVar "elem")) () (EApp (EApp (EApp (EVar "storedAt") (EVar "env")) (EListLit (ETuple (EVar "headExpr") (EVar "headType")))) (EDictApp "elem"))) (arm PWild () (ELit LUnit))))
(DTypeSig true "builtAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "builtAt" ((PVar "env") (PVar "built") (PVar "expected")) (EIf (EBinOp "&&" (EApp (EVar "givesSlots") (EVar "expected")) (EApp (EApp (EVar "meetsBuilt") (EVar "built")) (EVar "expected"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "built")) (EVar "expected"))) (DoExpr (EVar "True"))) (EVar "False")))
(DTypeSig true "givesSlots" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "givesSlots" ((PVar "expected")) (EBinOp "||" (EApp (EVar "monoHasQualifier") (EVar "expected")) (EApp (EVar "monoHasArrowInSlot") (EVar "expected"))))
(DTypeSig true "partInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "partInto" ((PVar "env") (PVar "e") (PVar "slot") (PVar "actual")) (EMatch (EApp (EVar "normalize") (EVar "actual")) (arm (POr (PCon "TQual" PWild PWild) (PCon "TVar" PWild)) () (EVar "actual")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "checkedInto") (EApp (EVar "inArgumentBuilt") (EVar "env"))) (EVar "e")) (EVar "slot")) (EVar "actual")))))
(DTypeSig false "inArgumentBuilt" (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))
(DFunDef false "inArgumentBuilt" ((PVar "env")) (EMatch (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcBuilding") (arm (PCon "Some" (PTuple (PVar "callee") (PVar "domain"))) () (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcCallee" (EVar "callee")) (fa "dcArgument" (EApp (EVar "Some") (EApp (EVar "PartOfArgument") (EVar "domain")))))))))) (arm (PCon "None") () (EVar "env"))))
(DTypeSig true "meetsBuilt" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "meetsBuilt" ((PVar "res") (PVar "expected")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "res")) (EApp (EVar "normalize") (EVar "expected"))) (arm (PTuple (PCon "TFun" PWild PWild (PVar "a")) (PCon "TFun" PWild PWild (PVar "b"))) () (EApp (EApp (EVar "meetsBuilt") (EVar "a")) (EVar "b"))) (arm PWild () (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "headTyconNameMono") (EVar "expected"))) (EApp (EVar "isApplied") (EVar "expected"))) (EApp (EVar "not") (EApp (EApp (EVar "spineHeadsClash") (EVar "res")) (EVar "expected")))))))
(DTypeSig false "isApplied" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isApplied" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "returningAtSlots" (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "returningAtSlots" ((PCon "None") PWild (PVar "dom")) (EVar "dom"))
(DFunDef false "returningAtSlots" ((PCon "Some" (PVar "res")) (PVar "expected") (PVar "dom")) (ELetGroup ((lgb "returning" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EVar "row")) (EApp (EVar "returning") (EVar "b")))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "atSlots") (EVar "res")) (EVar "expected")) (EVar "other"))))))) (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "TFun") (EVar "a")) (EVar "row")) (EApp (EVar "returning") (EVar "b")))) (arm PWild () (EVar "dom")))))
(DTypeSig true "parameterSlot" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "parameterSlot" ((PVar "dom") (PVar "built") (PVar "expected")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "dom")) (EVar "built")) (arm (PTuple (PCon "TVar" (PVar "cell")) (PCon "Some" (PVar "res"))) () (EApp (EApp (EApp (EVar "slotFor") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "res")) (EVar "expected"))) (arm PWild () (EVar "None"))))
(DTypeSig true "funDomain" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "funDomain" ((PVar "_mctx") (PCon "TFun" (PVar "a") PWild PWild)) (EVar "a"))
(DFunDef false "funDomain" ((PVar "mctx") PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))
(DTypeSig true "argumentInto" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "argumentInto" ((PVar "env") (PVar "arg") (PVar "dom") (PVar "xt")) (EApp (EApp (EApp (EApp (EApp (EVar "argumentIntoOrd") (EVar "SlotFirst")) (EVar "env")) (EVar "arg")) (EVar "dom")) (EVar "xt")))
(DTypeSig true "argumentIntoOrd" (TyFun (TyCon "OperandOrder") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "argumentIntoOrd" ((PVar "order") (PVar "env") (PVar "arg") (PVar "dom") (PVar "xt")) (EBlock (DoExpr (EMatch (EVar "arg") (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "dom")) (EVar "xt"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TQual" (PVar "d") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "unknownAtSlot") (EFieldAccess (EVar "env") "teDyn")) (EVar "xt")) (EVar "d")) (EVar "q"))) (DoLet false false (PTuple (PVar "mistyped") PWild) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "order")) (EVar "True")) (EVar "d")) (EVar "xt"))))) (DoExpr (EIf (EApp (EVar "not") (EVar "mistyped")) (EApp (EApp (EApp (EApp (EVar "wantSlotAuthority") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "xt")) (EApp (EApp (EApp (EApp (EApp (EVar "argumentAuthority") (EApp (EVar "fieldTypeOf") (EFieldAccess (EVar "env") "teDyn"))) (EVar "env")) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "arg")) (EVar "xt"))) (EVar "q")) (ELit LUnit))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "unifyIntoOrd") (EFieldAccess (EVar "env") "teDyn")) (EVar "order")) (EVar "True")) (EVar "dom")) (EVar "xt")))))))
(DTypeSig true "checkedInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "checkedInto" ((PVar "env") (PVar "e") (PVar "expected") (PVar "actual")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "expected")) (EVar "actual"))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "expected")) (arm (PCon "TQual" PWild PWild) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "exprLoc") (EVar "e"))) (EVar "env"))) (EApp (EVar "Some") (EVar "e"))) (EVar "expected")) (EVar "actual"))) (DoExpr (EVar "expected")))) (arm PWild () (EVar "actual"))))))
(DTypeSig true "returnedInto" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "returnedInto" ((PVar "env") (PVar "e") (PVar "expected") (PVar "actual")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcDo")) (EApp (EApp (EVar "typesClash") (EVar "expected")) (EVar "actual"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refuseReturned") (EApp (EApp (EVar "dynAtIfSome") (EApp (EVar "valueSpanLoc") (EVar "e"))) (EFieldAccess (EVar "env") "teDyn"))) (EVar "expected")) (EVar "actual"))) (DoExpr (EVar "expected"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "checkedInto") (EVar "env")) (EVar "e")) (EVar "expected")) (EVar "actual")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "joinDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono"))) (TyCon "Mono"))))))
(DFunDef false "joinDeclared" ((PVar "dyn") (PVar "context") (PCon "Some" (PVar "expected")) (PVar "values")) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "dyn") "dcDo")) (EApp (EVar "not") (EApp (EApp (EVar "ofAnotherType") (EVar "expected")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "values"))))) (EBlock (DoLet false false (PTuple (PVar "apart") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "value"))) (EApp (EApp (EVar "typesClash") (EVar "expected")) (EVar "value")))) (EVar "values"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EApp (EVar "refuseReturned") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "dyn")) (EVar "context")) (EVar "loc")) (EVar "expected")) (EVar "value"))) (EVar "expected")) (EVar "value")))) (EVar "apart"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EVar "expected") (EApp (EApp (EApp (EVar "joinValueTypes") (EVar "dyn")) (EVar "context")) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "joinDeclared" ((PVar "dyn") (PVar "context") PWild (PVar "values")) (EApp (EApp (EApp (EVar "joinValueTypes") (EVar "dyn")) (EVar "context")) (EVar "values")))
(DTypeSig false "ofAnotherType" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "ofAnotherType" (PWild (PList)) (EVar "False"))
(DFunDef false "ofAnotherType" ((PVar "expected") (PCons (PVar "value") (PVar "values"))) (EBinOp "&&" (EApp (EApp (EVar "typesClash") (EVar "expected")) (EVar "value")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "typesClash") (EVar "value"))) (EVar "values")))))
(DTypeSig false "refuseReturned" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "refuseReturned" ((PVar "dyn") (PVar "expected") (PVar "actual")) (EApp (EApp (EApp (EApp (EVar "unifyInto") (ERecordUpdate (EVar "dyn") ((fa "dcArgument" (EApp (EVar "Some") (EApp (EApp (EVar "ReturnedValue") (EVar "expected")) (EVar "actual"))))))) (EVar "True")) (EVar "expected")) (EVar "actual")))
(DTypeSig true "storedAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Expr") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "storedAt" ((PVar "env") (PVar "members") (PVar "elem")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "e") (PVar "ty"))) (EApp (EApp (EApp (EApp (EVar "recordValueFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EDictApp "elem")) (EVar "ty")))) (EVar "members")))
