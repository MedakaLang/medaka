# META
source_lines=287
stages=DESUGAR,MARK
# SOURCE
-- Impls whose head is not well formed: an argument count its interface does not have, or an
-- argument of another kind.  The impl is reported where it is declared; these say whether a
-- goal reaches one, so that the goal is not reported a second time, and whether a goal is
-- itself ill kinded.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_diag` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_types.{ModuleCtx(..)}
import types.tc_param_kinds.{kindOfParams, kindClashes, headKindsIn}
import types.tc_class_env.{ceRowOfIface, ceRowTyparams, ceParamKindsAt}
import types.tc_decl_envs.{
  ClassEnv(..), ImplEnv(..), ImplRow(..), Kind(..), AliasDecl
}
import types.tc_mono.{matchTyMonos, tyAppSpine}
import types.tc_impl_env.{
  ieRowIface, ieRowRequires, scopeRows, ieRowsAll, ieRowsRequiring,
  ieRowIfaceMatches, ieRowOfIface, ieRowTys
}
import types.tc_env.{tyTabKey, declEnvsOrdOf, tabNameLookup}
import frontend.ast.{TabKey(..), Ty(..), TyConOrigin(..), mapTyFull}
import types.repr.{IfaceRef(..), Mono(..), normalize}
import support.ordmap.{
  omSize,
  OrdMap,
}
import list.{
  drop,
  filterMap,
  get,
  mapWithIndex,
  take,
}
import support.util.{
  anyList,
  listLen,
}

-- An alias left in an impl's head is one applied to the wrong number of arguments:
-- `stampGraphDecls` expands every other.  The impl's own check reports it, and nothing
-- says which type its writer meant, so every other reader of the head takes any type at
-- that position (`openMalformedHead`).
export
markMalformedHeads : OrdMap (List (TabKey, AliasDecl)) -> ImplEnv -> ImplEnv
markMalformedHeads byName env = ImplEnv { env |
  ieMalformedHeads =
    omSize byName > 0
      && anyList
        (row => anyList (tyHoldsAlias byName) (ieRowTys row))
        env.ieRows,
}

tyHoldsAlias : OrdMap (List (TabKey, AliasDecl)) -> Ty -> Bool
tyHoldsAlias aliases ty =
  snd
    (mapTyFull
      (t => match t
        TyCon { tyConName = n, tyConOrigin = o } =>
          (t, isSome (tabNameLookup aliases (tyTabKey o n)))
        _ => (t, False))
      ty)

-- Whether an impl of [iface] whose head its own check rejects admits the goal [args].
export
malformedHeadReaches : ModuleCtx -> IfaceRef -> List Mono -> Bool
malformedHeadReaches mctx iface args =
  headsMayBeMalformed mctx
    && anyList
      ((owner, opened) =>
        ieRowIfaceMatches owner iface && isSome (matchTyMonos opened args))
      (malformedHeads mctx)

-- The heads and the `requires` of the impls in scope their own checks reject, opened
-- (`openedHead`), each with its interface.  A `requires` poses its goal wherever the
-- impl is used, over a type nothing can have an impl for.  A goal is reported once the
-- module's declarations are registered, so the answer to the first holds for every
-- later one.
malformedHeads : ModuleCtx -> List (IfaceRef, List Ty)
malformedHeads mctx = match mctx.mcCells.malformedHeadsRef.value
  Some heads => heads
  None =>
    let impls = mctx.mcCells.bodyImplEnvRef.value
    let openedOf (iface, tys) =
      map (opened => (iface, opened)) (openedHead mctx iface tys)
    let heads =
      filterMap
        openedOf
        (map (row => (ieRowIface row, ieRowTys row)) (ieRowsAll impls)
          ++ flatMap requiredHeads (ieRowsRequiring impls))
    mctx.mcCells.malformedHeadsRef := Some heads
    heads

requiredHeads : ImplRow -> List (IfaceRef, List Ty)
requiredHeads row =
  map
    (r => (
      IfaceRef { irName = r.requireHead, irOrigin = r.requireOrigin },
      r.requireArgs,
    ))
    (ieRowRequires row)

-- Whether the goal [args] of [iface] is one a wrong number of interface arguments
-- explains: the goal has another number than [iface] has parameters, as a refused
-- constraint poses it, or a head with another number agrees with it on the
-- arguments both have.
export
wrongCountReaches : ClassEnv -> ImplEnv -> IfaceRef -> List Mono -> Bool
wrongCountReaches ce env iface args =
  let agrees =
    tys =>
      let shared = min (listLen tys) (listLen args)
      isSome (matchTyMonos (take shared tys) (take shared args))
  match ceRowOfIface ce iface
    None => False
    Some row =>
      listLen args /= listLen (ceRowTyparams row)
        || anyList
          (r => ieRowOfIface iface r && agrees (ieRowTys r))
          (scopeRows env.ieScope env.ieWrongCount)

-- A constructor applied to the wrong arguments for its kinds is reported before any
-- goal is solved, and a misapplied alias is marked when the graph's impls are filed, so
-- with neither no head is judged.
headsMayBeMalformed : ModuleCtx -> Bool
headsMayBeMalformed mctx =
  mctx.mcGraph.typeErrorsSticky.value
    || mctx.mcCells.bodyImplEnvRef.value.ieMalformedHeads

-- The head [tys] of an impl of [iface] with any type at each position holding a
-- misapplied alias or a constructor that is not of the position's kind; `None` for a
-- head with neither.
export
openedHead : ModuleCtx -> IfaceRef -> List Ty -> Option (List Ty)
openedHead mctx iface tys
  | headsMayBeMalformed mctx =
    let slots = map Some (ifaceKindsHere mctx iface)
    match openHeadTys (headJudgeOf mctx) slots "0" tys
      (opened, True) => Some opened
      (_, False) => None
  | otherwise = None

-- [row]'s head as a reader other than the impl's own check takes it.
export
openMalformedHead : ModuleCtx -> ImplRow -> List Ty
openMalformedHead mctx row =
  match openedHead mctx (ieRowIface row) (ieRowTys row)
    Some opened => opened
    None => ieRowTys row

-- The kinds of [iface]'s parameters, none for an interface not known here.
ifaceKindsHere : ModuleCtx -> IfaceRef -> List Kind
ifaceKindsHere mctx iface =
  let envs = mctx.mcGraph.declEnvsRef.value
  let cur = declEnvsOrdOf mctx.mcCells.currentModuleRef.value envs
  optionOr [] (ceParamKindsAt cur envs.deIfaces iface.irOrigin iface.irName)

-- What an impl's head is judged with: the parameter kinds of a type constructor, and
-- whether a name is an alias.
data HeadJudge = HeadJudge {
  hjKinds : TyConOrigin -> String -> Option (List Kind),
  hjAlias : TyConOrigin -> String -> Bool,
}

headJudgeOf : ModuleCtx -> HeadJudge
headJudgeOf mctx = HeadJudge {
  hjKinds = headKindsIn mctx.mcCells.dataParamNameIndexRef.value,
  hjAlias =
    o n =>
      isSome
        (tabNameLookup
          mctx.mcGraph.declEnvsRef.value.deAliasesByName
          (tyTabKey o n)),
}

-- Whether a head whose parameters have kinds [params], applied to [nArgs] arguments, is
-- refused at a position of kind [want].  Neither unknown kind is judged.
kindMisfits : Option Kind -> Option (List Kind) -> Int -> Bool
kindMisfits _ None _ = False
kindMisfits want (Some params) nArgs =
  nArgs > listLen params
    || (match want
      Some k => kindClashes (kindOfParams (drop nArgs params)) k
      None => False)

-- [tys] at positions of kinds [wants], each refused occurrence, its arguments
-- included, replaced by a variable of its own, and whether there was one.  The
-- variable is named by its place, [at] and the argument positions below it: a digit
-- starts no name a program writes, and a dot would make it an alias's parameter
-- (`unplacedParam` in types/tc_diag_text).
openHeadTys : HeadJudge ->
  List (Option Kind) ->
  String ->
  List Ty ->
  (List Ty, Bool)
openHeadTys judge wants at tys =
  let opened =
    mapWithIndex
      (i t =>
        openHeadTy
          judge
          (optionOr None (get i wants))
          "\{at}/\{intToString i}"
          t)
      tys
  (map fst opened, anyList snd opened)

openHeadTy : HeadJudge -> Option Kind -> String -> Ty -> (Ty, Bool)
openHeadTy judge want at ty
  | option False takesTerm want && isPlainType ty = (TyVar at, True)
  | otherwise = openTypeHead judge want at ty

-- Whether a position of kind [k] takes a row or an authority, for which no plain type
-- stands (`rowArgOf`, `authArgOf` in types/tc_decls_types).
takesTerm : Kind -> Bool
takesTerm (KRow | KAuth _ _) = True
takesTerm (KType | KArrow _ _) = False

isPlainType : Ty -> Bool
isPlainType (TyCon {} | TyApp _ _ | TyFun _ _ | TyTuple _) = True
isPlainType _ = False

openTypeHead : HeadJudge -> Option Kind -> String -> Ty -> (Ty, Bool)
openTypeHead judge want at ty = match tyAppSpine ty
  (hd@(TyCon { tyConName = n, tyConOrigin = o }), args) =>
    let params = judge.hjKinds o n
    if judge.hjAlias o n || kindMisfits want params (listLen args) then
      (TyVar at, True)
    else
      openHeadArgs judge (map Some (optionOr [] params)) at hd args
  (TyFun a b, []) => match openHeadTys judge [Some KType, Some KType] at [a, b]
    ([a2, b2], found) => (TyFun a2 b2, found)
    _ => (ty, False)
  (TyTuple ts, []) =>
    let (opened, found) = openHeadTys judge (map (_ => Some KType) ts) at ts
    (TyTuple opened, found)
  (hd, args) => openHeadArgs judge [] at hd args

openHeadArgs : HeadJudge ->
  List (Option Kind) ->
  String ->
  Ty ->
  List Ty ->
  (Ty, Bool)
openHeadArgs judge wants at hd args =
  let (opened, found) = openHeadTys judge wants at args
  (fold (acc arg => TyApp acc arg) hd opened, found)

-- Whether the goal [args] of [iface] is over a type that is of no kind, as one taken
-- from a refused written type is.  Unification keeps kinds, so no other goal is.
export
goalIsIllKinded : ModuleCtx -> IfaceRef -> List Mono -> Bool
goalIsIllKinded mctx iface args =
  mctx.mcGraph.typeErrorsSticky.value
    && anyMisfit
      (headKindsIn mctx.mcCells.dataParamNameIndexRef.value)
      (map Some (ifaceKindsHere mctx iface))
      args

anyMisfit : (TyConOrigin -> String -> Option (List Kind)) ->
  List (Option Kind) ->
  List Mono ->
  Bool
anyMisfit kinds wants monos =
  anyList
    identity
    (mapWithIndex
      (i m => monoMisfits kinds (optionOr None (get i wants)) m)
      monos)

monoMisfits : (TyConOrigin -> String -> Option (List Kind)) ->
  Option Kind ->
  Mono ->
  Bool
monoMisfits kinds want mono = match monoAppSpine mono
  (TCon n o, args) =>
    let params = kinds o n
    kindMisfits want params (listLen args)
      || anyMisfit kinds (map Some (optionOr [] params)) args
  (TFun a _ b, []) => anyMisfit kinds [Some KType, Some KType] [a, b]
  (_, args) => anyMisfit kinds [] args

monoAppSpine : Mono -> (Mono, List Mono)
monoAppSpine mono = go [] mono
  where
    go args m = match normalize m
      TApp f x => go (x :: args) f
      hd => (hd, args)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "kindOfParams" false) (mem "kindClashes" false) (mem "headKindsIn" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceRowOfIface" false) (mem "ceRowTyparams" false) (mem "ceParamKindsAt" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ClassEnv" true) (mem "ImplEnv" true) (mem "ImplRow" true) (mem "Kind" true) (mem "AliasDecl" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "matchTyMonos" false) (mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowIface" false) (mem "ieRowRequires" false) (mem "scopeRows" false) (mem "ieRowsAll" false) (mem "ieRowsRequiring" false) (mem "ieRowIfaceMatches" false) (mem "ieRowOfIface" false) (mem "ieRowTys" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "tyTabKey" false) (mem "declEnvsOrdOf" false) (mem "tabNameLookup" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "mapTyFull" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "get" false) (mem "mapWithIndex" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "listLen" false))))
(DTypeSig true "markMalformedHeads" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "markMalformedHeads" ((PVar "byName") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieMalformedHeads" (EBinOp "&&" (EBinOp ">" (EApp (EVar "omSize") (EVar "byName")) (ELit (LInt 0))) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EApp (EApp (EVar "anyList") (EApp (EVar "tyHoldsAlias") (EVar "byName"))) (EApp (EVar "ieRowTys") (EVar "row"))))) (EFieldAccess (EVar "env") "ieRows")))))))
(DTypeSig false "tyHoldsAlias" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "tyHoldsAlias" ((PVar "aliases") (PVar "ty")) (EApp (EVar "snd") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) () (ETuple (EVar "t") (EApp (EVar "isSome") (EApp (EApp (EVar "tabNameLookup") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))) (arm PWild () (ETuple (EVar "t") (EVar "False")))))) (EVar "ty"))))
(DTypeSig true "malformedHeadReaches" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "malformedHeadReaches" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EVar "headsMayBeMalformed") (EVar "mctx")) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "owner") (PVar "opened"))) (EBinOp "&&" (EApp (EApp (EVar "ieRowIfaceMatches") (EVar "owner")) (EVar "iface")) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EVar "opened")) (EVar "args")))))) (EApp (EVar "malformedHeads") (EVar "mctx")))))
(DTypeSig false "malformedHeads" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "malformedHeads" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "malformedHeadsRef") "value") (arm (PCon "Some" (PVar "heads")) () (EVar "heads")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "impls") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoLet false true (PVar "openedOf") (ELam ((PTuple (PVar "iface") (PVar "tys"))) (EApp (EApp (EVar "map") (ELam ((PVar "opened")) (ETuple (EVar "iface") (EVar "opened")))) (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys"))))) (DoLet false false (PVar "heads") (EApp (EApp (EVar "filterMap") (EVar "openedOf")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "ieRowIface") (EVar "row")) (EApp (EVar "ieRowTys") (EVar "row"))))) (EApp (EVar "ieRowsAll") (EVar "impls"))) (EApp (EApp (EVar "flatMap") (EVar "requiredHeads")) (EApp (EVar "ieRowsRequiring") (EVar "impls")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "malformedHeadsRef")) (EApp (EVar "Some") (EVar "heads")))) (DoExpr (EVar "heads"))))))
(DTypeSig false "requiredHeads" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "requiredHeads" ((PVar "row")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EFieldAccess (EVar "r") "requireHead")) (fa "irOrigin" (EFieldAccess (EVar "r") "requireOrigin")))) (EFieldAccess (EVar "r") "requireArgs")))) (EApp (EVar "ieRowRequires") (EVar "row"))))
(DTypeSig true "wrongCountReaches" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "wrongCountReaches" ((PVar "ce") (PVar "env") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "agrees") (ELam ((PVar "tys")) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EVar "min") (EApp (EVar "listLen") (EVar "tys"))) (EApp (EVar "listLen") (EVar "args")))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EApp (EVar "take") (EVar "shared")) (EVar "tys"))) (EApp (EApp (EVar "take") (EVar "shared")) (EVar "args")))))))) (DoExpr (EMatch (EApp (EApp (EVar "ceRowOfIface") (EVar "ce")) (EVar "iface")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "row")) () (EBinOp "||" (EBinOp "/=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "row")))) (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "r")) (EApp (EVar "agrees") (EApp (EVar "ieRowTys") (EVar "r")))))) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieWrongCount")))))))))
(DTypeSig false "headsMayBeMalformed" (TyFun (TyCon "ModuleCtx") (TyCon "Bool")))
(DFunDef false "headsMayBeMalformed" ((PVar "mctx")) (EBinOp "||" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value") "ieMalformedHeads")))
(DTypeSig true "openedHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Ty")))))))
(DFunDef false "openedHead" ((PVar "mctx") (PVar "iface") (PVar "tys")) (EIf (EApp (EVar "headsMayBeMalformed") (EVar "mctx")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "ifaceKindsHere") (EVar "mctx")) (EVar "iface")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EApp (EVar "headJudgeOf") (EVar "mctx"))) (EVar "slots")) (ELit (LString "0"))) (EVar "tys")) (arm (PTuple (PVar "opened") (PCon "True")) () (EApp (EVar "Some") (EVar "opened"))) (arm (PTuple PWild (PCon "False")) () (EVar "None"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "openMalformedHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "openMalformedHead" ((PVar "mctx") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EApp (EVar "ieRowIface") (EVar "row"))) (EApp (EVar "ieRowTys") (EVar "row"))) (arm (PCon "Some" (PVar "opened")) () (EVar "opened")) (arm (PCon "None") () (EApp (EVar "ieRowTys") (EVar "row")))))
(DTypeSig false "ifaceKindsHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceKindsHere" ((PVar "mctx") (PVar "iface")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "ceParamKindsAt") (EVar "cur")) (EFieldAccess (EVar "envs") "deIfaces")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))))))
(DData Private "HeadJudge" () ((variant "HeadJudge" (ConNamed (field "hjKinds" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "hjAlias" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "Bool"))))))) ())
(DTypeSig false "headJudgeOf" (TyFun (TyCon "ModuleCtx") (TyCon "HeadJudge")))
(DFunDef false "headJudgeOf" ((PVar "mctx")) (ERecordCreate "HeadJudge" ((fa "hjKinds" (EApp (EVar "headKindsIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))) (fa "hjAlias" (ELam ((PVar "o") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deAliasesByName")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))))))
(DTypeSig false "kindMisfits" (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "kindMisfits" (PWild (PCon "None") PWild) (EVar "False"))
(DFunDef false "kindMisfits" ((PVar "want") (PCon "Some" (PVar "params")) (PVar "nArgs")) (EBinOp "||" (EBinOp ">" (EVar "nArgs") (EApp (EVar "listLen") (EVar "params"))) (EMatch (EVar "want") (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "kindClashes") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "nArgs")) (EVar "params")))) (EVar "k"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "openHeadTys" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))))
(DFunDef false "openHeadTys" ((PVar "judge") (PVar "wants") (PVar "at") (PVar "tys")) (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "openHeadTy") (EVar "judge")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "wants")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EVar "t")))) (EVar "tys"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "fst")) (EVar "opened")) (EApp (EApp (EVar "anyList") (EVar "snd")) (EVar "opened"))))))
(DTypeSig false "openHeadTy" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "openHeadTy" ((PVar "judge") (PVar "want") (PVar "at") (PVar "ty")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "takesTerm")) (EVar "want")) (EApp (EVar "isPlainType") (EVar "ty"))) (ETuple (EApp (EVar "TyVar") (EVar "at")) (EVar "True")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "openTypeHead") (EVar "judge")) (EVar "want")) (EVar "at")) (EVar "ty")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "takesTerm" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "takesTerm" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DFunDef false "takesTerm" ((POr (PCon "KType") (PCon "KArrow" PWild PWild))) (EVar "False"))
(DTypeSig false "isPlainType" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isPlainType" ((POr (PRec "TyCon" () false) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild))) (EVar "True"))
(DFunDef false "isPlainType" (PWild) (EVar "False"))
(DTypeSig false "openTypeHead" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "openTypeHead" ((PVar "judge") (PVar "want") (PVar "at") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PAs "hd" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false)) (PVar "args")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EFieldAccess (EVar "judge") "hjKinds") (EVar "o")) (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EFieldAccess (EVar "judge") "hjAlias") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EVar "kindMisfits") (EVar "want")) (EVar "params")) (EApp (EVar "listLen") (EVar "args")))) (ETuple (EApp (EVar "TyVar") (EVar "at")) (EVar "True")) (EApp (EApp (EApp (EApp (EApp (EVar "openHeadArgs") (EVar "judge")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "params")))) (EVar "at")) (EVar "hd")) (EVar "args")))))) (arm (PTuple (PCon "TyFun" (PVar "a") (PVar "b")) (PList)) () (EMatch (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EListLit (EApp (EVar "Some") (EVar "KType")) (EApp (EVar "Some") (EVar "KType")))) (EVar "at")) (EListLit (EVar "a") (EVar "b"))) (arm (PTuple (PList (PVar "a2") (PVar "b2")) (PVar "found")) () (ETuple (EApp (EApp (EVar "TyFun") (EVar "a2")) (EVar "b2")) (EVar "found"))) (arm PWild () (ETuple (EVar "ty") (EVar "False"))))) (arm (PTuple (PCon "TyTuple" (PVar "ts")) (PList)) () (EBlock (DoLet false false (PTuple (PVar "opened") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "Some") (EVar "KType")))) (EVar "ts"))) (EVar "at")) (EVar "ts"))) (DoExpr (ETuple (EApp (EVar "TyTuple") (EVar "opened")) (EVar "found"))))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "openHeadArgs") (EVar "judge")) (EListLit)) (EVar "at")) (EVar "hd")) (EVar "args")))))
(DTypeSig false "openHeadArgs" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "Ty") (TyCon "Bool"))))))))
(DFunDef false "openHeadArgs" ((PVar "judge") (PVar "wants") (PVar "at") (PVar "hd") (PVar "args")) (EBlock (DoLet false false (PTuple (PVar "opened") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EVar "wants")) (EVar "at")) (EVar "args"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "TyApp") (EVar "acc")) (EVar "arg")))) (EVar "hd")) (EVar "opened")) (EVar "found")))))
(DTypeSig true "goalIsIllKinded" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "goalIsIllKinded" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EApp (EApp (EApp (EVar "anyMisfit") (EApp (EVar "headKindsIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "ifaceKindsHere") (EVar "mctx")) (EVar "iface")))) (EVar "args"))))
(DTypeSig false "anyMisfit" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "anyMisfit" ((PVar "kinds") (PVar "wants") (PVar "monos")) (EApp (EApp (EVar "anyList") (EVar "identity")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "m")) (EApp (EApp (EApp (EVar "monoMisfits") (EVar "kinds")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "wants")))) (EVar "m")))) (EVar "monos"))))
(DTypeSig false "monoMisfits" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "monoMisfits" ((PVar "kinds") (PVar "want") (PVar "mono")) (EMatch (EApp (EVar "monoAppSpine") (EVar "mono")) (arm (PTuple (PCon "TCon" (PVar "n") (PVar "o")) (PVar "args")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "kinds") (EVar "o")) (EVar "n"))) (DoExpr (EBinOp "||" (EApp (EApp (EApp (EVar "kindMisfits") (EVar "want")) (EVar "params")) (EApp (EVar "listLen") (EVar "args"))) (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "params")))) (EVar "args")))))) (arm (PTuple (PCon "TFun" (PVar "a") PWild (PVar "b")) (PList)) () (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EListLit (EApp (EVar "Some") (EVar "KType")) (EApp (EVar "Some") (EVar "KType")))) (EListLit (EVar "a") (EVar "b")))) (arm (PTuple PWild (PVar "args")) () (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EListLit)) (EVar "args")))))
(DTypeSig false "monoAppSpine" (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "monoAppSpine" ((PVar "mono")) (ELetGroup ((lgb "go" (clause ((PVar "args") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "go") (EBinOp "::" (EVar "x") (EVar "args"))) (EVar "f"))) (arm (PVar "hd") () (ETuple (EVar "hd") (EVar "args"))))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "mono"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "kindOfParams" false) (mem "kindClashes" false) (mem "headKindsIn" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceRowOfIface" false) (mem "ceRowTyparams" false) (mem "ceParamKindsAt" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ClassEnv" true) (mem "ImplEnv" true) (mem "ImplRow" true) (mem "Kind" true) (mem "AliasDecl" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "matchTyMonos" false) (mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowIface" false) (mem "ieRowRequires" false) (mem "scopeRows" false) (mem "ieRowsAll" false) (mem "ieRowsRequiring" false) (mem "ieRowIfaceMatches" false) (mem "ieRowOfIface" false) (mem "ieRowTys" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "tyTabKey" false) (mem "declEnvsOrdOf" false) (mem "tabNameLookup" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "mapTyFull" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "get" false) (mem "mapWithIndex" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "listLen" false))))
(DTypeSig true "markMalformedHeads" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "markMalformedHeads" ((PVar "byName") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieMalformedHeads" (EBinOp "&&" (EBinOp ">" (EApp (EVar "omSize") (EVar "byName")) (ELit (LInt 0))) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EApp (EApp (EVar "anyList") (EApp (EVar "tyHoldsAlias") (EVar "byName"))) (EApp (EVar "ieRowTys") (EVar "row"))))) (EFieldAccess (EVar "env") "ieRows")))))))
(DTypeSig false "tyHoldsAlias" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "tyHoldsAlias" ((PVar "aliases") (PVar "ty")) (EApp (EVar "snd") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) () (ETuple (EVar "t") (EApp (EVar "isSome") (EApp (EApp (EVar "tabNameLookup") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))) (arm PWild () (ETuple (EVar "t") (EVar "False")))))) (EVar "ty"))))
(DTypeSig true "malformedHeadReaches" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "malformedHeadReaches" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EVar "headsMayBeMalformed") (EVar "mctx")) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "owner") (PVar "opened"))) (EBinOp "&&" (EApp (EApp (EVar "ieRowIfaceMatches") (EVar "owner")) (EVar "iface")) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EVar "opened")) (EVar "args")))))) (EApp (EVar "malformedHeads") (EVar "mctx")))))
(DTypeSig false "malformedHeads" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "malformedHeads" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "malformedHeadsRef") "value") (arm (PCon "Some" (PVar "heads")) () (EVar "heads")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "impls") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoLet false true (PVar "openedOf") (ELam ((PTuple (PVar "iface") (PVar "tys"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "opened")) (ETuple (EVar "iface") (EVar "opened")))) (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys"))))) (DoLet false false (PVar "heads") (EApp (EApp (EMethodRef "filterMap") (EVar "openedOf")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "ieRowIface") (EVar "row")) (EApp (EVar "ieRowTys") (EVar "row"))))) (EApp (EVar "ieRowsAll") (EVar "impls"))) (EApp (EApp (EDictApp "flatMap") (EVar "requiredHeads")) (EApp (EVar "ieRowsRequiring") (EVar "impls")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "malformedHeadsRef")) (EApp (EVar "Some") (EVar "heads")))) (DoExpr (EVar "heads"))))))
(DTypeSig false "requiredHeads" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "requiredHeads" ((PVar "row")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EFieldAccess (EVar "r") "requireHead")) (fa "irOrigin" (EFieldAccess (EVar "r") "requireOrigin")))) (EFieldAccess (EVar "r") "requireArgs")))) (EApp (EVar "ieRowRequires") (EVar "row"))))
(DTypeSig true "wrongCountReaches" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "wrongCountReaches" ((PVar "ce") (PVar "env") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "agrees") (ELam ((PVar "tys")) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EMethodRef "min") (EApp (EVar "listLen") (EVar "tys"))) (EApp (EVar "listLen") (EVar "args")))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EApp (EVar "take") (EVar "shared")) (EVar "tys"))) (EApp (EApp (EVar "take") (EVar "shared")) (EVar "args")))))))) (DoExpr (EMatch (EApp (EApp (EVar "ceRowOfIface") (EVar "ce")) (EVar "iface")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "row")) () (EBinOp "||" (EBinOp "/=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "row")))) (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "r")) (EApp (EVar "agrees") (EApp (EVar "ieRowTys") (EVar "r")))))) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieWrongCount")))))))))
(DTypeSig false "headsMayBeMalformed" (TyFun (TyCon "ModuleCtx") (TyCon "Bool")))
(DFunDef false "headsMayBeMalformed" ((PVar "mctx")) (EBinOp "||" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value") "ieMalformedHeads")))
(DTypeSig true "openedHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Ty")))))))
(DFunDef false "openedHead" ((PVar "mctx") (PVar "iface") (PVar "tys")) (EIf (EApp (EVar "headsMayBeMalformed") (EVar "mctx")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "ifaceKindsHere") (EVar "mctx")) (EVar "iface")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EApp (EVar "headJudgeOf") (EVar "mctx"))) (EVar "slots")) (ELit (LString "0"))) (EVar "tys")) (arm (PTuple (PVar "opened") (PCon "True")) () (EApp (EVar "Some") (EVar "opened"))) (arm (PTuple PWild (PCon "False")) () (EVar "None"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "openMalformedHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "openMalformedHead" ((PVar "mctx") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EApp (EVar "ieRowIface") (EVar "row"))) (EApp (EVar "ieRowTys") (EVar "row"))) (arm (PCon "Some" (PVar "opened")) () (EVar "opened")) (arm (PCon "None") () (EApp (EVar "ieRowTys") (EVar "row")))))
(DTypeSig false "ifaceKindsHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceKindsHere" ((PVar "mctx") (PVar "iface")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "ceParamKindsAt") (EVar "cur")) (EFieldAccess (EVar "envs") "deIfaces")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))))))
(DData Private "HeadJudge" () ((variant "HeadJudge" (ConNamed (field "hjKinds" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "hjAlias" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "Bool"))))))) ())
(DTypeSig false "headJudgeOf" (TyFun (TyCon "ModuleCtx") (TyCon "HeadJudge")))
(DFunDef false "headJudgeOf" ((PVar "mctx")) (ERecordCreate "HeadJudge" ((fa "hjKinds" (EApp (EVar "headKindsIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))) (fa "hjAlias" (ELam ((PVar "o") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deAliasesByName")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))))))
(DTypeSig false "kindMisfits" (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "kindMisfits" (PWild (PCon "None") PWild) (EVar "False"))
(DFunDef false "kindMisfits" ((PVar "want") (PCon "Some" (PVar "params")) (PVar "nArgs")) (EBinOp "||" (EBinOp ">" (EVar "nArgs") (EApp (EVar "listLen") (EVar "params"))) (EMatch (EVar "want") (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "kindClashes") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "nArgs")) (EVar "params")))) (EVar "k"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "openHeadTys" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))))
(DFunDef false "openHeadTys" ((PVar "judge") (PVar "wants") (PVar "at") (PVar "tys")) (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "openHeadTy") (EVar "judge")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "wants")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EVar "t")))) (EVar "tys"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "opened")) (EApp (EApp (EVar "anyList") (EVar "snd")) (EVar "opened"))))))
(DTypeSig false "openHeadTy" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "openHeadTy" ((PVar "judge") (PVar "want") (PVar "at") (PVar "ty")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "takesTerm")) (EVar "want")) (EApp (EVar "isPlainType") (EVar "ty"))) (ETuple (EApp (EVar "TyVar") (EVar "at")) (EVar "True")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "openTypeHead") (EVar "judge")) (EVar "want")) (EVar "at")) (EVar "ty")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "takesTerm" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "takesTerm" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DFunDef false "takesTerm" ((POr (PCon "KType") (PCon "KArrow" PWild PWild))) (EVar "False"))
(DTypeSig false "isPlainType" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isPlainType" ((POr (PRec "TyCon" () false) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild))) (EVar "True"))
(DFunDef false "isPlainType" (PWild) (EVar "False"))
(DTypeSig false "openTypeHead" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "openTypeHead" ((PVar "judge") (PVar "want") (PVar "at") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PAs "hd" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false)) (PVar "args")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EFieldAccess (EVar "judge") "hjKinds") (EVar "o")) (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EFieldAccess (EVar "judge") "hjAlias") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EVar "kindMisfits") (EVar "want")) (EVar "params")) (EApp (EVar "listLen") (EVar "args")))) (ETuple (EApp (EVar "TyVar") (EVar "at")) (EVar "True")) (EApp (EApp (EApp (EApp (EApp (EVar "openHeadArgs") (EVar "judge")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "params")))) (EVar "at")) (EVar "hd")) (EVar "args")))))) (arm (PTuple (PCon "TyFun" (PVar "a") (PVar "b")) (PList)) () (EMatch (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EListLit (EApp (EVar "Some") (EVar "KType")) (EApp (EVar "Some") (EVar "KType")))) (EVar "at")) (EListLit (EVar "a") (EVar "b"))) (arm (PTuple (PList (PVar "a2") (PVar "b2")) (PVar "found")) () (ETuple (EApp (EApp (EVar "TyFun") (EVar "a2")) (EVar "b2")) (EVar "found"))) (arm PWild () (ETuple (EVar "ty") (EVar "False"))))) (arm (PTuple (PCon "TyTuple" (PVar "ts")) (PList)) () (EBlock (DoLet false false (PTuple (PVar "opened") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "Some") (EVar "KType")))) (EVar "ts"))) (EVar "at")) (EVar "ts"))) (DoExpr (ETuple (EApp (EVar "TyTuple") (EVar "opened")) (EVar "found"))))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "openHeadArgs") (EVar "judge")) (EListLit)) (EVar "at")) (EVar "hd")) (EVar "args")))))
(DTypeSig false "openHeadArgs" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "Ty") (TyCon "Bool"))))))))
(DFunDef false "openHeadArgs" ((PVar "judge") (PVar "wants") (PVar "at") (PVar "hd") (PVar "args")) (EBlock (DoLet false false (PTuple (PVar "opened") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EVar "wants")) (EVar "at")) (EVar "args"))) (DoExpr (ETuple (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "TyApp") (EVar "acc")) (EVar "arg")))) (EVar "hd")) (EVar "opened")) (EVar "found")))))
(DTypeSig true "goalIsIllKinded" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "goalIsIllKinded" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EApp (EApp (EApp (EVar "anyMisfit") (EApp (EVar "headKindsIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "ifaceKindsHere") (EVar "mctx")) (EVar "iface")))) (EVar "args"))))
(DTypeSig false "anyMisfit" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "anyMisfit" ((PVar "kinds") (PVar "wants") (PVar "monos")) (EApp (EApp (EVar "anyList") (EVar "identity")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "m")) (EApp (EApp (EApp (EVar "monoMisfits") (EVar "kinds")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "wants")))) (EVar "m")))) (EVar "monos"))))
(DTypeSig false "monoMisfits" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "monoMisfits" ((PVar "kinds") (PVar "want") (PVar "mono")) (EMatch (EApp (EVar "monoAppSpine") (EVar "mono")) (arm (PTuple (PCon "TCon" (PVar "n") (PVar "o")) (PVar "args")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "kinds") (EVar "o")) (EVar "n"))) (DoExpr (EBinOp "||" (EApp (EApp (EApp (EVar "kindMisfits") (EVar "want")) (EVar "params")) (EApp (EVar "listLen") (EVar "args"))) (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "params")))) (EVar "args")))))) (arm (PTuple (PCon "TFun" (PVar "a") PWild (PVar "b")) (PList)) () (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EListLit (EApp (EVar "Some") (EVar "KType")) (EApp (EVar "Some") (EVar "KType")))) (EListLit (EVar "a") (EVar "b")))) (arm (PTuple PWild (PVar "args")) () (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EListLit)) (EVar "args")))))
(DTypeSig false "monoAppSpine" (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "monoAppSpine" ((PVar "mono")) (ELetGroup ((lgb "go" (clause ((PVar "args") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "go") (EBinOp "::" (EVar "x") (EVar "args"))) (EVar "f"))) (arm (PVar "hd") () (ETuple (EVar "hd") (EVar "args"))))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "mono"))))
