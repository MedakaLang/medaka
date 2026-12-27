# META
source_lines=276
stages=DESUGAR,MARK
# SOURCE
-- The invocation summary: the effects a host can make an entry perform.
--
-- The host forces the entry, calls it, and may invoke any function value the
-- entry hands back. A function value the host supplies is the host's own, and
-- its row is not the entry's to answer for. So a row is charged exactly where
-- a function type (or an effect index) sits in a position the entry
-- controls, read by declared variance: a positive position, or an invariant
-- one, which is both. A head whose variance the summary cannot see is read
-- as invariant, so an unknown slot is charged rather than skipped.
--
-- A data head is also opened: every constructor field of its declaration is
-- read at the head's own position, so a row written inside a monomorphic
-- field is charged as well. Only the head's authority arguments are
-- substituted into its fields, and an opening is done once per (head,
-- position, authority arguments): a type or row argument is already
-- charged where it lands, by the argument walk at the slot's variance, so
-- substituting it would add nothing but a key that grows with the type.
-- That rests on the checker's variance table being the least fixpoint of
-- the declarations' occurrences, which `declEnvPolarityEntriesFix` computes
-- to convergence: a slot read as more covariant than its fields use it would
-- drop a charge here. An
-- abstract or builtin head has no visible fields and is read through its
-- variance only.
--
-- A variable is the host's to answer for, but not one that a goal of the
-- scheme's context names: the instance that answers the goal determines it
-- (EFFECTS-SEMANTICS §6.9), and the host chooses no instance.  So where such a
-- variable stands in a charged position, the summary charges what a value of any
-- type the goal has, or an instance able to answer it is declared at, could
-- perform, and the same of each goal that shares a variable with it.
import types.repr.{
  Scheme(..), Mono(..), Tyvar(..), normalize, spineParts, tupleSpine, ppMono
}
import types.effect_authority.{Authority, authVars, authvarId}
import types.effect_rows.{
  Atom, EffRow, atomAuth, atomsUnion, effrowLabels, effvarId, rowFlat
}
import support.util.{joinWith}
import list.{filterMap, partition, unique}
import map as M
import map.{Map}

-- A goal of a scheme's context: as written, its types, and those that the instances able to
-- answer it are declared at.  [cgUnanswered] are those of it and of the goals below it that no
-- instance of the program answers, as written.
public export data ContextGoal = ContextGoal {
  cgGoal : String,
  cgArgs : List Mono,
  cgAnswered : List Mono,
  cgUnanswered : List String,
}

-- What a host can reach through an entry: the atoms it performs, and the goals of its context
-- that decide what more it does while no instance of the program answers them.  A module that
-- imports the entry's can declare one, which may give a value that performs anything.
-- [ivAnswered] are the goals that decide so and that the program does answer: a host that
-- answers one by an instance of its own supplies that code, as it supplies a function value.
-- A goal that is one type variable is none of them: its instance chooses no type, since the
-- host that calls the entry names the variable's.
public export data Invocation = Invocation {
  ivAtoms : List Atom,
  ivUnanswered : List String,
  ivAnswered : List String,
}

public export data Variance = VCo | VContra | VInv

public export data InvocationOps = InvocationOps {
  -- The variance of each parameter of the head's declaration, in order;
  -- `None` when the summary cannot see the declaration.
  headVariances : Mono -> Option (List Variance),
  -- The field types of every constructor of an applied head's declaration,
  -- its authority parameters instantiated at the head's authority
  -- arguments; empty for an abstract or builtin head.
  appliedFields : Mono -> List Mono,
  -- A key naming the head's declaration.
  headKey : Mono -> String,
}

-- What a host can reach through [scheme]: its forcing row, and every row charged by the walk
-- above.
export
invocationSummary : InvocationOps -> List ContextGoal -> Scheme -> Invocation
invocationSummary ops context (Forall _ _ _ _ force mono) =
  let (Walk atoms open _) =
    reach ops VCo mono (chargeRow VCo force (Walk [] M.empty M.empty))
  chargeContext ops context open Invocation {
    ivAtoms = atoms,
    ivUnanswered = [],
    ivAnswered = [],
  }

-- [reached] with what each goal of [context] that names a variable of [open] adds, and then
-- of each that names a variable of such a goal.
-- A type an instance gives a variable can stand anywhere in one, so each is read as an
-- invariant slot is.
chargeContext : InvocationOps ->
  List ContextGoal ->
  Map Int Unit ->
  Invocation ->
  Invocation
chargeContext ops context open reached =
  let names (_, vars) = any (v => M.has v open) (M.keys vars)
  match partition names (map (g => (g, variablesOf g.cgArgs)) context)
    ([], _) => reached
    (charged, rest) =>
      let types = flatMap ((g, _) => g.cgArgs ++ g.cgAnswered) charged
      let (Walk performed _ _) =
        reachAll ops VInv types (Walk [] M.empty M.empty)
      chargeContext ops (map fst rest) (M.unions
        (open :: map snd charged)) Invocation {
        ivAtoms = atomsUnion reached.ivAtoms performed,
        ivUnanswered =
          unique
            (reached.ivUnanswered
              ++ flatMap ((g, _) => g.cgUnanswered) charged),
        ivAnswered =
          unique
            (reached.ivAnswered
              ++ filterMap
                ((g, _) =>
                  if isEmpty g.cgUnanswered && not (isOneVariable g.cgArgs) then
                    Some g.cgGoal
                  else
                    None)
                charged),
      }

isOneVariable : List Mono -> Bool
isOneVariable [t] = match normalize t
  TVar _ => True
  _ => False
isOneVariable _ = False

-- The variables of [types], each by the one number it has among types, rows and
-- authorities.
variablesOf : List Mono -> Map Int Unit
variablesOf types = fold (acc t => addVariables t acc) M.empty types

addVariables : Mono -> Map Int Unit -> Map Int Unit
addVariables t acc = match normalize t
  TVar cell => M.insert (typeKey cell) () acc
  TCon _ _ | TRigid _ => acc
  TApp a b => addVariables b (addVariables a acc)
  TFun a row b => addVariables b (addRow row (addVariables a acc))
  TQual a q => addAuthority q (addVariables a acc)
  TEff row => addRow row acc
  TAuth q => addAuthority q acc

addRow : EffRow -> Map Int Unit -> Map Int Unit
addRow row acc =
  let (atoms, tails) = rowFlat row
  fold
    (m cell => M.insert (indexKey (effvarId cell)) () m)
    (fold (m atom => addAuthority (atomAuth atom) m) acc atoms)
    tails

addAuthority : Authority -> Map Int Unit -> Map Int Unit
addAuthority q acc =
  fold (m cell => M.insert (indexKey (authvarId cell)) () m) acc (authVars q)

typeKey : Ref Tyvar -> Int
typeKey cell = 2 * tyvarIdOf cell

indexKey : Int -> Int
indexKey id = 2 * id + 1

tyvarIdOf : Ref Tyvar -> Int
tyvarIdOf cell = match !cell
  Unbound id _ => id
  Link _ => panic "a normalized type variable is linked"

-- The walk's state: the atoms charged so far, the variables in charged positions, and
-- the openings done, each keyed by head, position and authority arguments.
data Walk = Walk (List Atom) (Map Int Unit) (Map String Unit)

reach : InvocationOps -> Variance -> Mono -> Walk -> Walk
reach ops pol m st = match normalize m
  TFun dom row res =>
    let charged = chargeRow pol row st
    reach ops pol res (reach ops (flipV pol) dom charged)
  TEff row => chargeRow pol row st
  TQual inner _ => reach ops pol inner st
  TApp a b => match tupleSpine (TApp a b)
    Some elems => reachAll ops pol elems st
    None =>
      let (h, args) = spineParts (TApp a b)
      let inside = reachArgs ops pol (ops.headVariances h) 0 args st
      openHead ops pol (TApp a b) h args (match normalize h
        TVar cell => chargeVariable pol cell inside
        _ => inside)
  h@(TCon _ _) => openHead ops pol h h [] st
  TVar cell => chargeVariable pol cell st
  _ => st

chargeVariable : Variance -> Ref Tyvar -> Walk -> Walk
chargeVariable VContra _ st = st
chargeVariable _ cell (Walk atoms open done) =
  Walk atoms (M.insert (typeKey cell) () open) done

chargeRow : Variance -> EffRow -> Walk -> Walk
chargeRow VContra _ st = st
chargeRow _ row (Walk atoms open done) =
  Walk (atomsUnion atoms (effrowLabels row)) (addRow row open) done

reachAll : InvocationOps -> Variance -> List Mono -> Walk -> Walk
reachAll ops pol xs0 st0 = go xs0 st0
  where
    go [] st = st
    go (m :: rest) st = go rest (reach ops pol m st)

-- Each argument at the head's variance for its slot, composed with the
-- context; a slot the head does not declare is invariant.
reachArgs : InvocationOps ->
  Variance ->
  Option (List Variance) ->
  Int ->
  List Mono ->
  Walk ->
  Walk
reachArgs ops pol vs i0 xs0 st0 = go i0 xs0 st0
  where
    go _ [] st = st
    go i (arg :: rest) st =
      let slot = match vs
        Some known => varianceAt known i
        None => VInv
      go (i + 1) rest (reach ops (mulV pol slot) arg st)

-- Open an applied head once per (position, authority arguments).
openHead : InvocationOps ->
  Variance ->
  Mono ->
  Mono ->
  List Mono ->
  Walk ->
  Walk
openHead ops pol applied h args (Walk atoms open done) =
  let key =
    "\{ops.headKey h}@\{varianceTag pol}:\{joinWith "," (authorityArgs args)}"
  if M.has key done then
    Walk atoms open done
  else
    reachAll
      ops
      pol
      (ops.appliedFields applied)
      (Walk atoms open (M.insert key () done))

authorityArgs : List Mono -> List String
authorityArgs [] = []
authorityArgs (a :: rest) = match normalize a
  TAuth q => ppMono (TAuth q) :: authorityArgs rest
  _ => authorityArgs rest

varianceAt : List Variance -> Int -> Variance
varianceAt [] _ = VInv
varianceAt (v :: rest) i = if i <= 0 then v else varianceAt rest (i - 1)

flipV : Variance -> Variance
flipV VCo = VContra
flipV VContra = VCo
flipV VInv = VInv

-- Sign composition: `VCo` is the unit and `VInv` absorbs.
mulV : Variance -> Variance -> Variance
mulV VInv _ = VInv
mulV _ VInv = VInv
mulV VCo v = v
mulV VContra VCo = VContra
mulV VContra VContra = VCo

varianceTag : Variance -> String
varianceTag VCo = "+"
varianceTag VContra = "-"
varianceTag VInv = "="
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false) (mem "spineParts" false) (mem "tupleSpine" false) (mem "ppMono" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" false) (mem "authVars" false) (mem "authvarId" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "EffRow" false) (mem "atomAuth" false) (mem "atomsUnion" false) (mem "effrowLabels" false) (mem "effvarId" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "partition" false) (mem "unique" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DData Public "ContextGoal" () ((variant "ContextGoal" (ConNamed (field "cgGoal" (TyCon "String")) (field "cgArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "cgAnswered" (TyApp (TyCon "List") (TyCon "Mono"))) (field "cgUnanswered" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Invocation" () ((variant "Invocation" (ConNamed (field "ivAtoms" (TyApp (TyCon "List") (TyCon "Atom"))) (field "ivUnanswered" (TyApp (TyCon "List") (TyCon "String"))) (field "ivAnswered" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Variance" () ((variant "VCo" (ConPos)) (variant "VContra" (ConPos)) (variant "VInv" (ConPos))) ())
(DData Public "InvocationOps" () ((variant "InvocationOps" (ConNamed (field "headVariances" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Variance"))))) (field "appliedFields" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))) (field "headKey" (TyFun (TyCon "Mono") (TyCon "String")))))) ())
(DTypeSig true "invocationSummary" (TyFun (TyCon "InvocationOps") (TyFun (TyApp (TyCon "List") (TyCon "ContextGoal")) (TyFun (TyCon "Scheme") (TyCon "Invocation")))))
(DFunDef false "invocationSummary" ((PVar "ops") (PVar "context") (PCon "Forall" PWild PWild PWild PWild (PVar "force") (PVar "mono"))) (EBlock (DoLet false false (PCon "Walk" (PVar "atoms") (PVar "open") PWild) (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EVar "VCo")) (EVar "mono")) (EApp (EApp (EApp (EVar "chargeRow") (EVar "VCo")) (EVar "force")) (EApp (EApp (EApp (EVar "Walk") (EListLit)) (EVar "M.empty")) (EVar "M.empty"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "chargeContext") (EVar "ops")) (EVar "context")) (EVar "open")) (ERecordCreate "Invocation" ((fa "ivAtoms" (EVar "atoms")) (fa "ivUnanswered" (EListLit)) (fa "ivAnswered" (EListLit))))))))
(DTypeSig false "chargeContext" (TyFun (TyCon "InvocationOps") (TyFun (TyApp (TyCon "List") (TyCon "ContextGoal")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Invocation") (TyCon "Invocation"))))))
(DFunDef false "chargeContext" ((PVar "ops") (PVar "context") (PVar "open") (PVar "reached")) (EBlock (DoLet false true (PVar "names") (ELam ((PTuple PWild (PVar "vars"))) (EApp (EApp (EVar "any") (ELam ((PVar "v")) (EApp (EApp (EVar "M.has") (EVar "v")) (EVar "open")))) (EApp (EVar "M.keys") (EVar "vars"))))) (DoExpr (EMatch (EApp (EApp (EVar "partition") (EVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "g")) (ETuple (EVar "g") (EApp (EVar "variablesOf") (EFieldAccess (EVar "g") "cgArgs"))))) (EVar "context"))) (arm (PTuple (PList) PWild) () (EVar "reached")) (arm (PTuple (PVar "charged") (PVar "rest")) () (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "g") PWild)) (EBinOp "++" (EFieldAccess (EVar "g") "cgArgs") (EFieldAccess (EVar "g") "cgAnswered")))) (EVar "charged"))) (DoLet false false (PCon "Walk" (PVar "performed") PWild PWild) (EApp (EApp (EApp (EApp (EVar "reachAll") (EVar "ops")) (EVar "VInv")) (EVar "types")) (EApp (EApp (EApp (EVar "Walk") (EListLit)) (EVar "M.empty")) (EVar "M.empty")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "chargeContext") (EVar "ops")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "rest"))) (EApp (EVar "M.unions") (EBinOp "::" (EVar "open") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "charged"))))) (ERecordCreate "Invocation" ((fa "ivAtoms" (EApp (EApp (EVar "atomsUnion") (EFieldAccess (EVar "reached") "ivAtoms")) (EVar "performed"))) (fa "ivUnanswered" (EApp (EVar "unique") (EBinOp "++" (EFieldAccess (EVar "reached") "ivUnanswered") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "g") PWild)) (EFieldAccess (EVar "g") "cgUnanswered"))) (EVar "charged"))))) (fa "ivAnswered" (EApp (EVar "unique") (EBinOp "++" (EFieldAccess (EVar "reached") "ivAnswered") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "g") PWild)) (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "g") "cgUnanswered")) (EApp (EVar "not") (EApp (EVar "isOneVariable") (EFieldAccess (EVar "g") "cgArgs")))) (EApp (EVar "Some") (EFieldAccess (EVar "g") "cgGoal")) (EVar "None")))) (EVar "charged")))))))))))))))
(DTypeSig false "isOneVariable" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "isOneVariable" ((PList (PVar "t"))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DFunDef false "isOneVariable" (PWild) (EVar "False"))
(DTypeSig false "variablesOf" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "variablesOf" ((PVar "types")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "addVariables") (EVar "t")) (EVar "acc")))) (EVar "M.empty")) (EVar "types")))
(DTypeSig false "addVariables" (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "addVariables" ((PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "typeKey") (EVar "cell"))) (ELit LUnit)) (EVar "acc"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild)) () (EVar "acc")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "addVariables") (EVar "b")) (EApp (EApp (EVar "addVariables") (EVar "a")) (EVar "acc")))) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EVar "addVariables") (EVar "b")) (EApp (EApp (EVar "addRow") (EVar "row")) (EApp (EApp (EVar "addVariables") (EVar "a")) (EVar "acc"))))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EApp (EApp (EVar "addAuthority") (EVar "q")) (EApp (EApp (EVar "addVariables") (EVar "a")) (EVar "acc")))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EVar "addRow") (EVar "row")) (EVar "acc"))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EVar "addAuthority") (EVar "q")) (EVar "acc")))))
(DTypeSig false "addRow" (TyFun (TyCon "EffRow") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "addRow" ((PVar "row") (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "indexKey") (EApp (EVar "effvarId") (EVar "cell")))) (ELit LUnit)) (EVar "m")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "atom")) (EApp (EApp (EVar "addAuthority") (EApp (EVar "atomAuth") (EVar "atom"))) (EVar "m")))) (EVar "acc")) (EVar "atoms"))) (EVar "tails")))))
(DTypeSig false "addAuthority" (TyFun (TyCon "Authority") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "addAuthority" ((PVar "q") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "indexKey") (EApp (EVar "authvarId") (EVar "cell")))) (ELit LUnit)) (EVar "m")))) (EVar "acc")) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "typeKey" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Int")))
(DFunDef false "typeKey" ((PVar "cell")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "tyvarIdOf") (EVar "cell"))))
(DTypeSig false "indexKey" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "indexKey" ((PVar "id")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "id")) (ELit (LInt 1))))
(DTypeSig false "tyvarIdOf" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Int")))
(DFunDef false "tyvarIdOf" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") PWild) () (EVar "id")) (arm (PCon "Link" PWild) () (EApp (EVar "panic") (ELit (LString "a normalized type variable is linked"))))))
(DData Private "Walk" () ((variant "Walk" (ConPos (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Unit"))))) ())
(DTypeSig false "reach" (TyFun (TyCon "InvocationOps") (TyFun (TyCon "Variance") (TyFun (TyCon "Mono") (TyFun (TyCon "Walk") (TyCon "Walk"))))))
(DFunDef false "reach" ((PVar "ops") (PVar "pol") (PVar "m") (PVar "st")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoLet false false (PVar "charged") (EApp (EApp (EApp (EVar "chargeRow") (EVar "pol")) (EVar "row")) (EVar "st"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EVar "pol")) (EVar "res")) (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EApp (EVar "flipV") (EVar "pol"))) (EVar "dom")) (EVar "charged")))))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EApp (EVar "chargeRow") (EVar "pol")) (EVar "row")) (EVar "st"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EVar "pol")) (EVar "inner")) (EVar "st"))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EMatch (EApp (EVar "tupleSpine") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))) (arm (PCon "Some" (PVar "elems")) () (EApp (EApp (EApp (EApp (EVar "reachAll") (EVar "ops")) (EVar "pol")) (EVar "elems")) (EVar "st"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "h") (PVar "args")) (EApp (EVar "spineParts") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b")))) (DoLet false false (PVar "inside") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reachArgs") (EVar "ops")) (EVar "pol")) (EApp (EFieldAccess (EVar "ops") "headVariances") (EVar "h"))) (ELit (LInt 0))) (EVar "args")) (EVar "st"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openHead") (EVar "ops")) (EVar "pol")) (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))) (EVar "h")) (EVar "args")) (EMatch (EApp (EVar "normalize") (EVar "h")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "chargeVariable") (EVar "pol")) (EVar "cell")) (EVar "inside"))) (arm PWild () (EVar "inside"))))))))) (arm (PAs "h" (PCon "TCon" PWild PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openHead") (EVar "ops")) (EVar "pol")) (EVar "h")) (EVar "h")) (EListLit)) (EVar "st"))) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "chargeVariable") (EVar "pol")) (EVar "cell")) (EVar "st"))) (arm PWild () (EVar "st"))))
(DTypeSig false "chargeVariable" (TyFun (TyCon "Variance") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Walk") (TyCon "Walk")))))
(DFunDef false "chargeVariable" ((PCon "VContra") PWild (PVar "st")) (EVar "st"))
(DFunDef false "chargeVariable" (PWild (PVar "cell") (PCon "Walk" (PVar "atoms") (PVar "open") (PVar "done"))) (EApp (EApp (EApp (EVar "Walk") (EVar "atoms")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "typeKey") (EVar "cell"))) (ELit LUnit)) (EVar "open"))) (EVar "done")))
(DTypeSig false "chargeRow" (TyFun (TyCon "Variance") (TyFun (TyCon "EffRow") (TyFun (TyCon "Walk") (TyCon "Walk")))))
(DFunDef false "chargeRow" ((PCon "VContra") PWild (PVar "st")) (EVar "st"))
(DFunDef false "chargeRow" (PWild (PVar "row") (PCon "Walk" (PVar "atoms") (PVar "open") (PVar "done"))) (EApp (EApp (EApp (EVar "Walk") (EApp (EApp (EVar "atomsUnion") (EVar "atoms")) (EApp (EVar "effrowLabels") (EVar "row")))) (EApp (EApp (EVar "addRow") (EVar "row")) (EVar "open"))) (EVar "done")))
(DTypeSig false "reachAll" (TyFun (TyCon "InvocationOps") (TyFun (TyCon "Variance") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Walk") (TyCon "Walk"))))))
(DFunDef false "reachAll" ((PVar "ops") (PVar "pol") (PVar "xs0") (PVar "st0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "st")) (EVar "st")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "st")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EVar "pol")) (EVar "m")) (EVar "st")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "st0"))))
(DTypeSig false "reachArgs" (TyFun (TyCon "InvocationOps") (TyFun (TyCon "Variance") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Variance"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Walk") (TyCon "Walk"))))))))
(DFunDef false "reachArgs" ((PVar "ops") (PVar "pol") (PVar "vs") (PVar "i0") (PVar "xs0") (PVar "st0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "st")) (EVar "st")) (clause ((PVar "i") (PCons (PVar "arg") (PVar "rest")) (PVar "st")) (EBlock (DoLet false false (PVar "slot") (EMatch (EVar "vs") (arm (PCon "Some" (PVar "known")) () (EApp (EApp (EVar "varianceAt") (EVar "known")) (EVar "i"))) (arm (PCon "None") () (EVar "VInv")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EApp (EApp (EVar "mulV") (EVar "pol")) (EVar "slot"))) (EVar "arg")) (EVar "st")))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0")) (EVar "st0"))))
(DTypeSig false "openHead" (TyFun (TyCon "InvocationOps") (TyFun (TyCon "Variance") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Walk") (TyCon "Walk"))))))))
(DFunDef false "openHead" ((PVar "ops") (PVar "pol") (PVar "applied") (PVar "h") (PVar "args") (PCon "Walk" (PVar "atoms") (PVar "open") (PVar "done"))) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EFieldAccess (EVar "ops") "headKey") (EVar "h")))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EApp (EVar "varianceTag") (EVar "pol")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EVar "authorityArgs") (EVar "args"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "done")) (EApp (EApp (EApp (EVar "Walk") (EVar "atoms")) (EVar "open")) (EVar "done")) (EApp (EApp (EApp (EApp (EVar "reachAll") (EVar "ops")) (EVar "pol")) (EApp (EFieldAccess (EVar "ops") "appliedFields") (EVar "applied"))) (EApp (EApp (EApp (EVar "Walk") (EVar "atoms")) (EVar "open")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (ELit LUnit)) (EVar "done"))))))))
(DTypeSig false "authorityArgs" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "authorityArgs" ((PList)) (EListLit))
(DFunDef false "authorityArgs" ((PCons (PVar "a") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TAuth" (PVar "q")) () (EBinOp "::" (EApp (EVar "ppMono") (EApp (EVar "TAuth") (EVar "q"))) (EApp (EVar "authorityArgs") (EVar "rest")))) (arm PWild () (EApp (EVar "authorityArgs") (EVar "rest")))))
(DTypeSig false "varianceAt" (TyFun (TyApp (TyCon "List") (TyCon "Variance")) (TyFun (TyCon "Int") (TyCon "Variance"))))
(DFunDef false "varianceAt" ((PList) PWild) (EVar "VInv"))
(DFunDef false "varianceAt" ((PCons (PVar "v") (PVar "rest")) (PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "v") (EApp (EApp (EVar "varianceAt") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "flipV" (TyFun (TyCon "Variance") (TyCon "Variance")))
(DFunDef false "flipV" ((PCon "VCo")) (EVar "VContra"))
(DFunDef false "flipV" ((PCon "VContra")) (EVar "VCo"))
(DFunDef false "flipV" ((PCon "VInv")) (EVar "VInv"))
(DTypeSig false "mulV" (TyFun (TyCon "Variance") (TyFun (TyCon "Variance") (TyCon "Variance"))))
(DFunDef false "mulV" ((PCon "VInv") PWild) (EVar "VInv"))
(DFunDef false "mulV" (PWild (PCon "VInv")) (EVar "VInv"))
(DFunDef false "mulV" ((PCon "VCo") (PVar "v")) (EVar "v"))
(DFunDef false "mulV" ((PCon "VContra") (PCon "VCo")) (EVar "VContra"))
(DFunDef false "mulV" ((PCon "VContra") (PCon "VContra")) (EVar "VCo"))
(DTypeSig false "varianceTag" (TyFun (TyCon "Variance") (TyCon "String")))
(DFunDef false "varianceTag" ((PCon "VCo")) (ELit (LString "+")))
(DFunDef false "varianceTag" ((PCon "VContra")) (ELit (LString "-")))
(DFunDef false "varianceTag" ((PCon "VInv")) (ELit (LString "=")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false) (mem "spineParts" false) (mem "tupleSpine" false) (mem "ppMono" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" false) (mem "authVars" false) (mem "authvarId" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "EffRow" false) (mem "atomAuth" false) (mem "atomsUnion" false) (mem "effrowLabels" false) (mem "effvarId" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "partition" false) (mem "unique" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DData Public "ContextGoal" () ((variant "ContextGoal" (ConNamed (field "cgGoal" (TyCon "String")) (field "cgArgs" (TyApp (TyCon "List") (TyCon "Mono"))) (field "cgAnswered" (TyApp (TyCon "List") (TyCon "Mono"))) (field "cgUnanswered" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Invocation" () ((variant "Invocation" (ConNamed (field "ivAtoms" (TyApp (TyCon "List") (TyCon "Atom"))) (field "ivUnanswered" (TyApp (TyCon "List") (TyCon "String"))) (field "ivAnswered" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Variance" () ((variant "VCo" (ConPos)) (variant "VContra" (ConPos)) (variant "VInv" (ConPos))) ())
(DData Public "InvocationOps" () ((variant "InvocationOps" (ConNamed (field "headVariances" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Variance"))))) (field "appliedFields" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))) (field "headKey" (TyFun (TyCon "Mono") (TyCon "String")))))) ())
(DTypeSig true "invocationSummary" (TyFun (TyCon "InvocationOps") (TyFun (TyApp (TyCon "List") (TyCon "ContextGoal")) (TyFun (TyCon "Scheme") (TyCon "Invocation")))))
(DFunDef false "invocationSummary" ((PVar "ops") (PVar "context") (PCon "Forall" PWild PWild PWild PWild (PVar "force") (PVar "mono"))) (EBlock (DoLet false false (PCon "Walk" (PVar "atoms") (PVar "open") PWild) (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EVar "VCo")) (EVar "mono")) (EApp (EApp (EApp (EVar "chargeRow") (EVar "VCo")) (EVar "force")) (EApp (EApp (EApp (EVar "Walk") (EListLit)) (EVar "M.empty")) (EVar "M.empty"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "chargeContext") (EVar "ops")) (EVar "context")) (EVar "open")) (ERecordCreate "Invocation" ((fa "ivAtoms" (EVar "atoms")) (fa "ivUnanswered" (EListLit)) (fa "ivAnswered" (EListLit))))))))
(DTypeSig false "chargeContext" (TyFun (TyCon "InvocationOps") (TyFun (TyApp (TyCon "List") (TyCon "ContextGoal")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Invocation") (TyCon "Invocation"))))))
(DFunDef false "chargeContext" ((PVar "ops") (PVar "context") (PVar "open") (PVar "reached")) (EBlock (DoLet false true (PVar "names") (ELam ((PTuple PWild (PVar "vars"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "v")) (EApp (EApp (EVar "M.has") (EVar "v")) (EVar "open")))) (EApp (EVar "M.keys") (EVar "vars"))))) (DoExpr (EMatch (EApp (EApp (EVar "partition") (EVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "g")) (ETuple (EVar "g") (EApp (EVar "variablesOf") (EFieldAccess (EVar "g") "cgArgs"))))) (EVar "context"))) (arm (PTuple (PList) PWild) () (EVar "reached")) (arm (PTuple (PVar "charged") (PVar "rest")) () (EBlock (DoLet false false (PVar "types") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "g") PWild)) (EBinOp "++" (EFieldAccess (EVar "g") "cgArgs") (EFieldAccess (EVar "g") "cgAnswered")))) (EVar "charged"))) (DoLet false false (PCon "Walk" (PVar "performed") PWild PWild) (EApp (EApp (EApp (EApp (EVar "reachAll") (EVar "ops")) (EVar "VInv")) (EVar "types")) (EApp (EApp (EApp (EVar "Walk") (EListLit)) (EVar "M.empty")) (EVar "M.empty")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "chargeContext") (EVar "ops")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "rest"))) (EApp (EVar "M.unions") (EBinOp "::" (EVar "open") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "charged"))))) (ERecordCreate "Invocation" ((fa "ivAtoms" (EApp (EApp (EVar "atomsUnion") (EFieldAccess (EVar "reached") "ivAtoms")) (EVar "performed"))) (fa "ivUnanswered" (EApp (EVar "unique") (EBinOp "++" (EFieldAccess (EVar "reached") "ivUnanswered") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "g") PWild)) (EFieldAccess (EVar "g") "cgUnanswered"))) (EVar "charged"))))) (fa "ivAnswered" (EApp (EVar "unique") (EBinOp "++" (EFieldAccess (EVar "reached") "ivAnswered") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "g") PWild)) (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "g") "cgUnanswered")) (EApp (EVar "not") (EApp (EVar "isOneVariable") (EFieldAccess (EVar "g") "cgArgs")))) (EApp (EVar "Some") (EFieldAccess (EVar "g") "cgGoal")) (EVar "None")))) (EVar "charged")))))))))))))))
(DTypeSig false "isOneVariable" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "isOneVariable" ((PList (PVar "t"))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DFunDef false "isOneVariable" (PWild) (EVar "False"))
(DTypeSig false "variablesOf" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "variablesOf" ((PVar "types")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "addVariables") (EVar "t")) (EVar "acc")))) (EVar "M.empty")) (EVar "types")))
(DTypeSig false "addVariables" (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "addVariables" ((PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "typeKey") (EVar "cell"))) (ELit LUnit)) (EVar "acc"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild)) () (EVar "acc")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "addVariables") (EVar "b")) (EApp (EApp (EVar "addVariables") (EVar "a")) (EVar "acc")))) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EVar "addVariables") (EVar "b")) (EApp (EApp (EVar "addRow") (EVar "row")) (EApp (EApp (EVar "addVariables") (EVar "a")) (EVar "acc"))))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EApp (EApp (EVar "addAuthority") (EVar "q")) (EApp (EApp (EVar "addVariables") (EVar "a")) (EVar "acc")))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EVar "addRow") (EVar "row")) (EVar "acc"))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EVar "addAuthority") (EVar "q")) (EVar "acc")))))
(DTypeSig false "addRow" (TyFun (TyCon "EffRow") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "addRow" ((PVar "row") (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "indexKey") (EApp (EVar "effvarId") (EVar "cell")))) (ELit LUnit)) (EVar "m")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "atom")) (EApp (EApp (EVar "addAuthority") (EApp (EVar "atomAuth") (EVar "atom"))) (EVar "m")))) (EVar "acc")) (EVar "atoms"))) (EVar "tails")))))
(DTypeSig false "addAuthority" (TyFun (TyCon "Authority") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "addAuthority" ((PVar "q") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "indexKey") (EApp (EVar "authvarId") (EVar "cell")))) (ELit LUnit)) (EVar "m")))) (EVar "acc")) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "typeKey" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Int")))
(DFunDef false "typeKey" ((PVar "cell")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "tyvarIdOf") (EVar "cell"))))
(DTypeSig false "indexKey" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "indexKey" ((PVar "id")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "id")) (ELit (LInt 1))))
(DTypeSig false "tyvarIdOf" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Int")))
(DFunDef false "tyvarIdOf" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") PWild) () (EVar "id")) (arm (PCon "Link" PWild) () (EApp (EVar "panic") (ELit (LString "a normalized type variable is linked"))))))
(DData Private "Walk" () ((variant "Walk" (ConPos (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Unit"))))) ())
(DTypeSig false "reach" (TyFun (TyCon "InvocationOps") (TyFun (TyCon "Variance") (TyFun (TyCon "Mono") (TyFun (TyCon "Walk") (TyCon "Walk"))))))
(DFunDef false "reach" ((PVar "ops") (PVar "pol") (PVar "m") (PVar "st")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoLet false false (PVar "charged") (EApp (EApp (EApp (EVar "chargeRow") (EVar "pol")) (EVar "row")) (EVar "st"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EVar "pol")) (EVar "res")) (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EApp (EVar "flipV") (EVar "pol"))) (EVar "dom")) (EVar "charged")))))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EApp (EVar "chargeRow") (EVar "pol")) (EVar "row")) (EVar "st"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EVar "pol")) (EVar "inner")) (EVar "st"))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EMatch (EApp (EVar "tupleSpine") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))) (arm (PCon "Some" (PVar "elems")) () (EApp (EApp (EApp (EApp (EVar "reachAll") (EVar "ops")) (EVar "pol")) (EVar "elems")) (EVar "st"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "h") (PVar "args")) (EApp (EVar "spineParts") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b")))) (DoLet false false (PVar "inside") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reachArgs") (EVar "ops")) (EVar "pol")) (EApp (EFieldAccess (EVar "ops") "headVariances") (EVar "h"))) (ELit (LInt 0))) (EVar "args")) (EVar "st"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openHead") (EVar "ops")) (EVar "pol")) (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))) (EVar "h")) (EVar "args")) (EMatch (EApp (EVar "normalize") (EVar "h")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "chargeVariable") (EVar "pol")) (EVar "cell")) (EVar "inside"))) (arm PWild () (EVar "inside"))))))))) (arm (PAs "h" (PCon "TCon" PWild PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "openHead") (EVar "ops")) (EVar "pol")) (EVar "h")) (EVar "h")) (EListLit)) (EVar "st"))) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "chargeVariable") (EVar "pol")) (EVar "cell")) (EVar "st"))) (arm PWild () (EVar "st"))))
(DTypeSig false "chargeVariable" (TyFun (TyCon "Variance") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Walk") (TyCon "Walk")))))
(DFunDef false "chargeVariable" ((PCon "VContra") PWild (PVar "st")) (EVar "st"))
(DFunDef false "chargeVariable" (PWild (PVar "cell") (PCon "Walk" (PVar "atoms") (PVar "open") (PVar "done"))) (EApp (EApp (EApp (EVar "Walk") (EVar "atoms")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "typeKey") (EVar "cell"))) (ELit LUnit)) (EVar "open"))) (EVar "done")))
(DTypeSig false "chargeRow" (TyFun (TyCon "Variance") (TyFun (TyCon "EffRow") (TyFun (TyCon "Walk") (TyCon "Walk")))))
(DFunDef false "chargeRow" ((PCon "VContra") PWild (PVar "st")) (EVar "st"))
(DFunDef false "chargeRow" (PWild (PVar "row") (PCon "Walk" (PVar "atoms") (PVar "open") (PVar "done"))) (EApp (EApp (EApp (EVar "Walk") (EApp (EApp (EVar "atomsUnion") (EVar "atoms")) (EApp (EVar "effrowLabels") (EVar "row")))) (EApp (EApp (EVar "addRow") (EVar "row")) (EVar "open"))) (EVar "done")))
(DTypeSig false "reachAll" (TyFun (TyCon "InvocationOps") (TyFun (TyCon "Variance") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Walk") (TyCon "Walk"))))))
(DFunDef false "reachAll" ((PVar "ops") (PVar "pol") (PVar "xs0") (PVar "st0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "st")) (EVar "st")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "st")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EVar "pol")) (EVar "m")) (EVar "st")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "st0"))))
(DTypeSig false "reachArgs" (TyFun (TyCon "InvocationOps") (TyFun (TyCon "Variance") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Variance"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Walk") (TyCon "Walk"))))))))
(DFunDef false "reachArgs" ((PVar "ops") (PVar "pol") (PVar "vs") (PVar "i0") (PVar "xs0") (PVar "st0")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "st")) (EVar "st")) (clause ((PVar "i") (PCons (PVar "arg") (PVar "rest")) (PVar "st")) (EBlock (DoLet false false (PVar "slot") (EMatch (EVar "vs") (arm (PCon "Some" (PVar "known")) () (EApp (EApp (EVar "varianceAt") (EVar "known")) (EVar "i"))) (arm (PCon "None") () (EVar "VInv")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "reach") (EVar "ops")) (EApp (EApp (EVar "mulV") (EVar "pol")) (EVar "slot"))) (EVar "arg")) (EVar "st")))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0")) (EVar "st0"))))
(DTypeSig false "openHead" (TyFun (TyCon "InvocationOps") (TyFun (TyCon "Variance") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Walk") (TyCon "Walk"))))))))
(DFunDef false "openHead" ((PVar "ops") (PVar "pol") (PVar "applied") (PVar "h") (PVar "args") (PCon "Walk" (PVar "atoms") (PVar "open") (PVar "done"))) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EFieldAccess (EVar "ops") "headKey") (EVar "h")))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EApp (EVar "varianceTag") (EVar "pol")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EVar "authorityArgs") (EVar "args"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "done")) (EApp (EApp (EApp (EVar "Walk") (EVar "atoms")) (EVar "open")) (EVar "done")) (EApp (EApp (EApp (EApp (EVar "reachAll") (EVar "ops")) (EVar "pol")) (EApp (EFieldAccess (EVar "ops") "appliedFields") (EVar "applied"))) (EApp (EApp (EApp (EVar "Walk") (EVar "atoms")) (EVar "open")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (ELit LUnit)) (EVar "done"))))))))
(DTypeSig false "authorityArgs" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "authorityArgs" ((PList)) (EListLit))
(DFunDef false "authorityArgs" ((PCons (PVar "a") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TAuth" (PVar "q")) () (EBinOp "::" (EApp (EVar "ppMono") (EApp (EVar "TAuth") (EVar "q"))) (EApp (EVar "authorityArgs") (EVar "rest")))) (arm PWild () (EApp (EVar "authorityArgs") (EVar "rest")))))
(DTypeSig false "varianceAt" (TyFun (TyApp (TyCon "List") (TyCon "Variance")) (TyFun (TyCon "Int") (TyCon "Variance"))))
(DFunDef false "varianceAt" ((PList) PWild) (EVar "VInv"))
(DFunDef false "varianceAt" ((PCons (PVar "v") (PVar "rest")) (PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "v") (EApp (EApp (EVar "varianceAt") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "flipV" (TyFun (TyCon "Variance") (TyCon "Variance")))
(DFunDef false "flipV" ((PCon "VCo")) (EVar "VContra"))
(DFunDef false "flipV" ((PCon "VContra")) (EVar "VCo"))
(DFunDef false "flipV" ((PCon "VInv")) (EVar "VInv"))
(DTypeSig false "mulV" (TyFun (TyCon "Variance") (TyFun (TyCon "Variance") (TyCon "Variance"))))
(DFunDef false "mulV" ((PCon "VInv") PWild) (EVar "VInv"))
(DFunDef false "mulV" (PWild (PCon "VInv")) (EVar "VInv"))
(DFunDef false "mulV" ((PCon "VCo") (PVar "v")) (EVar "v"))
(DFunDef false "mulV" ((PCon "VContra") (PCon "VCo")) (EVar "VContra"))
(DFunDef false "mulV" ((PCon "VContra") (PCon "VContra")) (EVar "VCo"))
(DTypeSig false "varianceTag" (TyFun (TyCon "Variance") (TyCon "String")))
(DFunDef false "varianceTag" ((PCon "VCo")) (ELit (LString "+")))
(DFunDef false "varianceTag" ((PCon "VContra")) (ELit (LString "-")))
(DFunDef false "varianceTag" ((PCon "VInv")) (ELit (LString "=")))
