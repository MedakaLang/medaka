# META
source_lines=165
stages=DESUGAR,MARK
# SOURCE
-- tc_slot_variance: the polarity of each argument slot of a type constructor, as unification
-- walks an application's spine, the slots of a type whose authority a use may not widen, and what
-- of a goal's authority an instance's dictionary already covers (`goalsAsServed`).  The
-- polarities themselves are `tc_decls_variance`'s.
--
-- Spec: EFFECTS section 6.4 (inferred variance, invariant indices), section 6.9 (the goals an
-- instance serves).
--
-- Closure rule: this module may not import `tc_unify` or a module above it.

import types.tc_types.{ModuleCtx}
import types.tc_decl_envs.{Polarity(..)}
import types.tc_mono.{headTyconMono, monoSpineDepth}
import types.repr.{IfaceRef, Mono(..), normalize, tupleTagArity}
import types.tc_env.{ifaceTabKey}
import frontend.ast.{identOriginFold, Ident(..), Ns(..), TabKey(..)}
import types.registry.{HeadKey(..)}
import list.{drop, replicate}
import types.invocation_basis.{paramPolaritiesByName}

-- The polarities of a type's parameters.  `Ref` and `Array` have no declaration to infer
-- them from, so `paramPolaritiesByName` answers for the two, where every reader passes: an
-- entry in the table itself would be lost when a module's table is replaced
-- (`declEnvSeedDataUniverse`).  A type declared over them inherits their invariance.
paramPolaritiesOf : ModuleCtx -> TabKey -> Option (List Polarity)
paramPolaritiesOf mctx key =
  paramPolaritiesByName mctx.mcCells.dataParamPolarityIdxRef.value key

export
monoHasNonCovariantSlot : ModuleCtx -> Mono -> Bool
monoHasNonCovariantSlot mctx t = match normalize t
  TApp a b =>
    monoSlotNonCovariant mctx a
      || monoHasNonCovariantSlot mctx a
      || monoHasNonCovariantSlot mctx b
  TFun a _ b => monoHasNonCovariantSlot mctx a || monoHasNonCovariantSlot mctx b
  TVar _ | TCon _ _ | TRigid _ | TEff _ | TQual _ _ | TAuth _ => False

-- Whether the slot applied at the node above [hd] must hold its argument by
-- equality: every slot but one the checker reads as covariant.  The same read
-- `paramVarianceGuard` makes, so the two agree on which slots count.
monoSlotNonCovariant : ModuleCtx -> Mono -> Bool
monoSlotNonCovariant mctx hd = match slotVariance mctx hd
  SlotCovariant => False
  SlotFixed | SlotUnseen => True

-- What the checker can say of the slot applied at the node above [hd].  A slot
-- nothing fills reads as covariant: no effect can be dropped through it.
-- [SlotUnseen] is a slot with no variance to read (`openSlotPolarities`); it
-- is held by equality like a fixed one, and differs only in that solving a
-- variable head can still give it a variance.
public export data SlotVariance = SlotCovariant | SlotFixed | SlotUnseen

export
slotVariance : ModuleCtx -> Mono -> SlotVariance
slotVariance mctx hd = nextSlot (openSlotPolarities mctx hd)

export
nextSlot : Option (List Polarity) -> SlotVariance
nextSlot (Some ((PCo | PPhantom) :: _)) = SlotCovariant
nextSlot (Some (_ :: _)) = SlotFixed
nextSlot (Some [] | None) = SlotUnseen

-- The polarities of the slots still open above [head], the next one applied
-- first, or None when the head has no variance the checker can read: a type
-- variable, flexible or rigid, stands for any constructor, and a declaration
-- with no recorded row (an `extern data`, which has no constructor fields to
-- derive one from) says nothing about its parameters.  `List` and the tuples
-- are the language's own and covariant.  This is the one reader of a slot's
-- variance: a directed flow, a join and an equality all ask it, so none of them
-- can read an unseen slot as covariant while another holds it fixed.
export
openSlotPolarities : ModuleCtx -> Mono -> Option (List Polarity)
openSlotPolarities mctx head = match headTyconMono head
  Some (HkDecl key) =>
    let slot = monoSpineDepth head
    match paramPolaritiesOf mctx key
      Some polarities => Some (drop slot polarities)
      None => map (drop slot) (builtinPolarities key)
  _ => None

-- `List` and the tuples have no declaration to record a polarity row for.
export
builtinPolarities : TabKey -> Option (List Polarity)
builtinPolarities (TkIdent (Ident NsType origin name)) =
  if not (identOriginFold True (_ => False) origin) then
    None
  else if name == "List" then
    Some [PCo]
  else
    map (arity => replicate arity PCo) (tupleTagArity name)
builtinPolarities _ = None

export
producedSlotCovariants : ModuleCtx -> Mono -> List Bool
producedSlotCovariants mctx head = match openSlotPolarities mctx head
  Some polarities => map isCovariantPolarity polarities
  None => []

isCovariantPolarity : Polarity -> Bool
isCovariantPolarity (PCo | PPhantom) = True
isCovariantPolarity _ = False

-- Sign composition over {+1, -1, 0} ≅ {PCo, PContra, PInv}: commutative, `PCo`
-- is the unit and `PInv` absorbs; `PPhantom`, no occurrence at all, absorbs
-- even `PInv` (an occurrence through a slot nothing fills is no occurrence).
export
polMul : Polarity -> Polarity -> Polarity
polMul PPhantom _ = PPhantom
polMul _ PPhantom = PPhantom
polMul PInv _ = PInv
polMul _ PInv = PInv
polMul PCo q = q
polMul PContra PCo = PContra
polMul PContra PContra = PCo

-- [goals] with each qualifier forgotten that a dictionary built at [heads]
-- covers, so that what is left is what the instance owes.
--
-- A dictionary of [iface] is a record over the interface's parameters, and one
-- built at a type serves a goal at another where the first record is usable as
-- the second (proved in `formal/effect-core/EffectCore/Variance.lean`).
-- A head's type is unqualified, the wider of the two, so that holds where the
-- parameter's polarity and the signs on the way down to the qualifier compose to
-- `PContra`: every method takes a value of that type in and none gives one out.
-- It holds at every type where they compose to `PPhantom`.
-- An interface with no row is held at every position.
--
-- A position where the head has a variable, or the type one was given, is left
-- alone: the variable takes the goal's type whole, and wherever it repeats it is
-- one type.
export
goalsAsServed : ModuleCtx -> IfaceRef -> List Mono -> List Mono -> List Mono
goalsAsServed mctx iface heads0 goals0 =
  let key = ifaceTabKey iface.irOrigin iface.irName
  go (optionOr [] (paramPolaritiesOf mctx key)) heads0 goals0
  where
    go (q :: qs) (h :: hs) (g :: gs) = goalAsServed mctx q h g :: go qs hs gs
    go _ _ goals = goals

goalAsServed : ModuleCtx -> Polarity -> Mono -> Mono -> Mono
goalAsServed mctx sign0 head0 goal0 = go sign0 head0 goal0
  where
    go sign head goal = match (sign, normalize head, normalize goal)
      (PInv, _, held) => held
      (_, TVar _ | TQual _ _, held) => held
      (PContra | PPhantom, h, TQual g _) => go sign h g
      (_, h, TQual g q) => TQual (go sign h g) q
      (_, TApp h1 h2, TApp g1 g2) =>
        TApp (go sign h1 g1) (go (polMul sign (nextSlotPolarity mctx g1)) h2 g2)
      (_, TFun h1 _ h2, TFun g1 row g2) =>
        TFun (go (polMul sign PContra) h1 g1) row (go sign h2 g2)
      (_, _, held) => held

-- The polarity of the slot applied at the node above [hd]; one with no variance
-- to read is invariant.
nextSlotPolarity : ModuleCtx -> Mono -> Polarity
nextSlotPolarity mctx hd = match openSlotPolarities mctx hd
  Some (q :: _) => q
  Some [] | None => PInv

export
polarityAt : List Polarity -> Int -> Polarity
polarityAt [] _ = PCo
polarityAt (q :: rest) i = if i <= 0 then q else polarityAt rest (i - 1)
# DESUGAR
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Polarity" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconMono" false) (mem "monoSpineDepth" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" true) (mem "normalize" false) (mem "tupleTagArity" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "identOriginFold" false) (mem "Ident" true) (mem "Ns" true) (mem "TabKey" true))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "replicate" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "paramPolaritiesByName" false))))
(DTypeSig false "paramPolaritiesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "paramPolaritiesOf" ((PVar "mctx") (PVar "key")) (EApp (EApp (EVar "paramPolaritiesByName") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamPolarityIdxRef") "value")) (EVar "key")))
(DTypeSig true "monoHasNonCovariantSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "monoHasNonCovariantSlot" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "monoSlotNonCovariant") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "a"))) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "||" (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "b")))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TQual" PWild PWild) (PCon "TAuth" PWild)) () (EVar "False"))))
(DTypeSig false "monoSlotNonCovariant" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "monoSlotNonCovariant" ((PVar "mctx") (PVar "hd")) (EMatch (EApp (EApp (EVar "slotVariance") (EVar "mctx")) (EVar "hd")) (arm (PCon "SlotCovariant") () (EVar "False")) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EVar "True"))))
(DData Public "SlotVariance" () ((variant "SlotCovariant" (ConPos)) (variant "SlotFixed" (ConPos)) (variant "SlotUnseen" (ConPos))) ())
(DTypeSig true "slotVariance" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "SlotVariance"))))
(DFunDef false "slotVariance" ((PVar "mctx") (PVar "hd")) (EApp (EVar "nextSlot") (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "hd"))))
(DTypeSig true "nextSlot" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyCon "SlotVariance")))
(DFunDef false "nextSlot" ((PCon "Some" (PCons (POr (PCon "PCo") (PCon "PPhantom")) PWild))) (EVar "SlotCovariant"))
(DFunDef false "nextSlot" ((PCon "Some" (PCons PWild PWild))) (EVar "SlotFixed"))
(DFunDef false "nextSlot" ((POr (PCon "Some" (PList)) (PCon "None"))) (EVar "SlotUnseen"))
(DTypeSig true "openSlotPolarities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "openSlotPolarities" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EVar "headTyconMono") (EVar "head")) (arm (PCon "Some" (PCon "HkDecl" (PVar "key"))) () (EBlock (DoLet false false (PVar "slot") (EApp (EVar "monoSpineDepth") (EVar "head"))) (DoExpr (EMatch (EApp (EApp (EVar "paramPolaritiesOf") (EVar "mctx")) (EVar "key")) (arm (PCon "Some" (PVar "polarities")) () (EApp (EVar "Some") (EApp (EApp (EVar "drop") (EVar "slot")) (EVar "polarities")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EApp (EVar "drop") (EVar "slot"))) (EApp (EVar "builtinPolarities") (EVar "key")))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "builtinPolarities" (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity")))))
(DFunDef false "builtinPolarities" ((PCon "TkIdent" (PCon "Ident" (PCon "NsType") (PVar "origin") (PVar "name")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "identOriginFold") (EVar "True")) (ELam (PWild) (EVar "False"))) (EVar "origin"))) (EVar "None") (EIf (EBinOp "==" (EVar "name") (ELit (LString "List"))) (EApp (EVar "Some") (EListLit (EVar "PCo"))) (EApp (EApp (EVar "map") (ELam ((PVar "arity")) (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PCo")))) (EApp (EVar "tupleTagArity") (EVar "name"))))))
(DFunDef false "builtinPolarities" (PWild) (EVar "None"))
(DTypeSig true "producedSlotCovariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Bool")))))
(DFunDef false "producedSlotCovariants" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "head")) (arm (PCon "Some" (PVar "polarities")) () (EApp (EApp (EVar "map") (EVar "isCovariantPolarity")) (EVar "polarities"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "isCovariantPolarity" (TyFun (TyCon "Polarity") (TyCon "Bool")))
(DFunDef false "isCovariantPolarity" ((POr (PCon "PCo") (PCon "PPhantom"))) (EVar "True"))
(DFunDef false "isCovariantPolarity" (PWild) (EVar "False"))
(DTypeSig true "polMul" (TyFun (TyCon "Polarity") (TyFun (TyCon "Polarity") (TyCon "Polarity"))))
(DFunDef false "polMul" ((PCon "PPhantom") PWild) (EVar "PPhantom"))
(DFunDef false "polMul" (PWild (PCon "PPhantom")) (EVar "PPhantom"))
(DFunDef false "polMul" ((PCon "PInv") PWild) (EVar "PInv"))
(DFunDef false "polMul" (PWild (PCon "PInv")) (EVar "PInv"))
(DFunDef false "polMul" ((PCon "PCo") (PVar "q")) (EVar "q"))
(DFunDef false "polMul" ((PCon "PContra") (PCon "PCo")) (EVar "PContra"))
(DFunDef false "polMul" ((PCon "PContra") (PCon "PContra")) (EVar "PCo"))
(DTypeSig true "goalsAsServed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "goalsAsServed" ((PVar "mctx") (PVar "iface") (PVar "heads0") (PVar "goals0")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "q") (PVar "qs")) (PCons (PVar "h") (PVar "hs")) (PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "goalAsServed") (EVar "mctx")) (EVar "q")) (EVar "h")) (EVar "g")) (EApp (EApp (EApp (EVar "go") (EVar "qs")) (EVar "hs")) (EVar "gs")))) (clause (PWild PWild (PVar "goals")) (EVar "goals")))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramPolaritiesOf") (EVar "mctx")) (EVar "key")))) (EVar "heads0")) (EVar "goals0"))))))
(DTypeSig false "goalAsServed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Polarity") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "goalAsServed" ((PVar "mctx") (PVar "sign0") (PVar "head0") (PVar "goal0")) (ELetGroup ((lgb "go" (clause ((PVar "sign") (PVar "head") (PVar "goal")) (EMatch (ETuple (EVar "sign") (EApp (EVar "normalize") (EVar "head")) (EApp (EVar "normalize") (EVar "goal"))) (arm (PTuple (PCon "PInv") PWild (PVar "held")) () (EVar "held")) (arm (PTuple PWild (POr (PCon "TVar" PWild) (PCon "TQual" PWild PWild)) (PVar "held")) () (EVar "held")) (arm (PTuple (POr (PCon "PContra") (PCon "PPhantom")) (PVar "h") (PCon "TQual" (PVar "g") PWild)) () (EApp (EApp (EApp (EVar "go") (EVar "sign")) (EVar "h")) (EVar "g"))) (arm (PTuple PWild (PVar "h") (PCon "TQual" (PVar "g") (PVar "q"))) () (EApp (EApp (EVar "TQual") (EApp (EApp (EApp (EVar "go") (EVar "sign")) (EVar "h")) (EVar "g"))) (EVar "q"))) (arm (PTuple PWild (PCon "TApp" (PVar "h1") (PVar "h2")) (PCon "TApp" (PVar "g1") (PVar "g2"))) () (EApp (EApp (EVar "TApp") (EApp (EApp (EApp (EVar "go") (EVar "sign")) (EVar "h1")) (EVar "g1"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "polMul") (EVar "sign")) (EApp (EApp (EVar "nextSlotPolarity") (EVar "mctx")) (EVar "g1")))) (EVar "h2")) (EVar "g2")))) (arm (PTuple PWild (PCon "TFun" (PVar "h1") PWild (PVar "h2")) (PCon "TFun" (PVar "g1") (PVar "row") (PVar "g2"))) () (EApp (EApp (EApp (EVar "TFun") (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "polMul") (EVar "sign")) (EVar "PContra"))) (EVar "h1")) (EVar "g1"))) (EVar "row")) (EApp (EApp (EApp (EVar "go") (EVar "sign")) (EVar "h2")) (EVar "g2")))) (arm (PTuple PWild PWild (PVar "held")) () (EVar "held")))))) (EApp (EApp (EApp (EVar "go") (EVar "sign0")) (EVar "head0")) (EVar "goal0"))))
(DTypeSig false "nextSlotPolarity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Polarity"))))
(DFunDef false "nextSlotPolarity" ((PVar "mctx") (PVar "hd")) (EMatch (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "hd")) (arm (PCon "Some" (PCons (PVar "q") PWild)) () (EVar "q")) (arm (POr (PCon "Some" (PList)) (PCon "None")) () (EVar "PInv"))))
(DTypeSig true "polarityAt" (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyFun (TyCon "Int") (TyCon "Polarity"))))
(DFunDef false "polarityAt" ((PList) PWild) (EVar "PCo"))
(DFunDef false "polarityAt" ((PCons (PVar "q") (PVar "rest")) (PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "q") (EApp (EApp (EVar "polarityAt") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))
# MARK
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Polarity" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconMono" false) (mem "monoSpineDepth" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" true) (mem "normalize" false) (mem "tupleTagArity" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "identOriginFold" false) (mem "Ident" true) (mem "Ns" true) (mem "TabKey" true))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "replicate" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "paramPolaritiesByName" false))))
(DTypeSig false "paramPolaritiesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "paramPolaritiesOf" ((PVar "mctx") (PVar "key")) (EApp (EApp (EVar "paramPolaritiesByName") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamPolarityIdxRef") "value")) (EVar "key")))
(DTypeSig true "monoHasNonCovariantSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "monoHasNonCovariantSlot" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "monoSlotNonCovariant") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "a"))) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "||" (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "monoHasNonCovariantSlot") (EVar "mctx")) (EVar "b")))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TQual" PWild PWild) (PCon "TAuth" PWild)) () (EVar "False"))))
(DTypeSig false "monoSlotNonCovariant" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "monoSlotNonCovariant" ((PVar "mctx") (PVar "hd")) (EMatch (EApp (EApp (EVar "slotVariance") (EVar "mctx")) (EVar "hd")) (arm (PCon "SlotCovariant") () (EVar "False")) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EVar "True"))))
(DData Public "SlotVariance" () ((variant "SlotCovariant" (ConPos)) (variant "SlotFixed" (ConPos)) (variant "SlotUnseen" (ConPos))) ())
(DTypeSig true "slotVariance" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "SlotVariance"))))
(DFunDef false "slotVariance" ((PVar "mctx") (PVar "hd")) (EApp (EVar "nextSlot") (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "hd"))))
(DTypeSig true "nextSlot" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyCon "SlotVariance")))
(DFunDef false "nextSlot" ((PCon "Some" (PCons (POr (PCon "PCo") (PCon "PPhantom")) PWild))) (EVar "SlotCovariant"))
(DFunDef false "nextSlot" ((PCon "Some" (PCons PWild PWild))) (EVar "SlotFixed"))
(DFunDef false "nextSlot" ((POr (PCon "Some" (PList)) (PCon "None"))) (EVar "SlotUnseen"))
(DTypeSig true "openSlotPolarities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "openSlotPolarities" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EVar "headTyconMono") (EVar "head")) (arm (PCon "Some" (PCon "HkDecl" (PVar "key"))) () (EBlock (DoLet false false (PVar "slot") (EApp (EVar "monoSpineDepth") (EVar "head"))) (DoExpr (EMatch (EApp (EApp (EVar "paramPolaritiesOf") (EVar "mctx")) (EVar "key")) (arm (PCon "Some" (PVar "polarities")) () (EApp (EVar "Some") (EApp (EApp (EVar "drop") (EVar "slot")) (EVar "polarities")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EApp (EVar "drop") (EVar "slot"))) (EApp (EVar "builtinPolarities") (EVar "key")))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "builtinPolarities" (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity")))))
(DFunDef false "builtinPolarities" ((PCon "TkIdent" (PCon "Ident" (PCon "NsType") (PVar "origin") (PVar "name")))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "identOriginFold") (EVar "True")) (ELam (PWild) (EVar "False"))) (EVar "origin"))) (EVar "None") (EIf (EBinOp "==" (EVar "name") (ELit (LString "List"))) (EApp (EVar "Some") (EListLit (EVar "PCo"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "arity")) (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PCo")))) (EApp (EVar "tupleTagArity") (EVar "name"))))))
(DFunDef false "builtinPolarities" (PWild) (EVar "None"))
(DTypeSig true "producedSlotCovariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Bool")))))
(DFunDef false "producedSlotCovariants" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "head")) (arm (PCon "Some" (PVar "polarities")) () (EApp (EApp (EMethodRef "map") (EVar "isCovariantPolarity")) (EVar "polarities"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "isCovariantPolarity" (TyFun (TyCon "Polarity") (TyCon "Bool")))
(DFunDef false "isCovariantPolarity" ((POr (PCon "PCo") (PCon "PPhantom"))) (EVar "True"))
(DFunDef false "isCovariantPolarity" (PWild) (EVar "False"))
(DTypeSig true "polMul" (TyFun (TyCon "Polarity") (TyFun (TyCon "Polarity") (TyCon "Polarity"))))
(DFunDef false "polMul" ((PCon "PPhantom") PWild) (EVar "PPhantom"))
(DFunDef false "polMul" (PWild (PCon "PPhantom")) (EVar "PPhantom"))
(DFunDef false "polMul" ((PCon "PInv") PWild) (EVar "PInv"))
(DFunDef false "polMul" (PWild (PCon "PInv")) (EVar "PInv"))
(DFunDef false "polMul" ((PCon "PCo") (PVar "q")) (EVar "q"))
(DFunDef false "polMul" ((PCon "PContra") (PCon "PCo")) (EVar "PContra"))
(DFunDef false "polMul" ((PCon "PContra") (PCon "PContra")) (EVar "PCo"))
(DTypeSig true "goalsAsServed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "goalsAsServed" ((PVar "mctx") (PVar "iface") (PVar "heads0") (PVar "goals0")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "q") (PVar "qs")) (PCons (PVar "h") (PVar "hs")) (PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "goalAsServed") (EVar "mctx")) (EVar "q")) (EVar "h")) (EVar "g")) (EApp (EApp (EApp (EVar "go") (EVar "qs")) (EVar "hs")) (EVar "gs")))) (clause (PWild PWild (PVar "goals")) (EVar "goals")))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramPolaritiesOf") (EVar "mctx")) (EVar "key")))) (EVar "heads0")) (EVar "goals0"))))))
(DTypeSig false "goalAsServed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Polarity") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "goalAsServed" ((PVar "mctx") (PVar "sign0") (PVar "head0") (PVar "goal0")) (ELetGroup ((lgb "go" (clause ((PVar "sign") (PVar "head") (PVar "goal")) (EMatch (ETuple (EVar "sign") (EApp (EVar "normalize") (EVar "head")) (EApp (EVar "normalize") (EVar "goal"))) (arm (PTuple (PCon "PInv") PWild (PVar "held")) () (EVar "held")) (arm (PTuple PWild (POr (PCon "TVar" PWild) (PCon "TQual" PWild PWild)) (PVar "held")) () (EVar "held")) (arm (PTuple (POr (PCon "PContra") (PCon "PPhantom")) (PVar "h") (PCon "TQual" (PVar "g") PWild)) () (EApp (EApp (EApp (EVar "go") (EVar "sign")) (EVar "h")) (EVar "g"))) (arm (PTuple PWild (PVar "h") (PCon "TQual" (PVar "g") (PVar "q"))) () (EApp (EApp (EVar "TQual") (EApp (EApp (EApp (EVar "go") (EVar "sign")) (EVar "h")) (EVar "g"))) (EVar "q"))) (arm (PTuple PWild (PCon "TApp" (PVar "h1") (PVar "h2")) (PCon "TApp" (PVar "g1") (PVar "g2"))) () (EApp (EApp (EVar "TApp") (EApp (EApp (EApp (EVar "go") (EVar "sign")) (EVar "h1")) (EVar "g1"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "polMul") (EVar "sign")) (EApp (EApp (EVar "nextSlotPolarity") (EVar "mctx")) (EVar "g1")))) (EVar "h2")) (EVar "g2")))) (arm (PTuple PWild (PCon "TFun" (PVar "h1") PWild (PVar "h2")) (PCon "TFun" (PVar "g1") (PVar "row") (PVar "g2"))) () (EApp (EApp (EApp (EVar "TFun") (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "polMul") (EVar "sign")) (EVar "PContra"))) (EVar "h1")) (EVar "g1"))) (EVar "row")) (EApp (EApp (EApp (EVar "go") (EVar "sign")) (EVar "h2")) (EVar "g2")))) (arm (PTuple PWild PWild (PVar "held")) () (EVar "held")))))) (EApp (EApp (EApp (EVar "go") (EVar "sign0")) (EVar "head0")) (EVar "goal0"))))
(DTypeSig false "nextSlotPolarity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Polarity"))))
(DFunDef false "nextSlotPolarity" ((PVar "mctx") (PVar "hd")) (EMatch (EApp (EApp (EVar "openSlotPolarities") (EVar "mctx")) (EVar "hd")) (arm (PCon "Some" (PCons (PVar "q") PWild)) () (EVar "q")) (arm (POr (PCon "Some" (PList)) (PCon "None")) () (EVar "PInv"))))
(DTypeSig true "polarityAt" (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyFun (TyCon "Int") (TyCon "Polarity"))))
(DFunDef false "polarityAt" ((PList) PWild) (EVar "PCo"))
(DFunDef false "polarityAt" ((PCons (PVar "q") (PVar "rest")) (PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "q") (EApp (EApp (EVar "polarityAt") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))
