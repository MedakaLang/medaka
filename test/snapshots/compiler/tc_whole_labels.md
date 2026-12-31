# META
source_lines=180
stages=DESUGAR,MARK
# SOURCE
-- tc_whole_labels: the reads of a label's whole authority that fixed a bound: which value
-- widened a parameter to everything the label covers, kept while a clause is inferred so that a
-- refused authority can name its cause.
--
-- Spec: EFFECTS section 5.
--
-- Closure rule: this module may not import `tc_unify` or a module above it.

import types.tc_diag_text.{
  authorityWholeLabelCause, authorityUnheldCause, locKey, authorityPathRefusal
}
import types.tc_types.{ModuleCtx}
import types.tc_held.{WholeLabelRead(..)}
import types.effect_domain.{orderKey}
import types.effect_authority.{
  Authority(..), Authvar(..), authIsTop, authNorm, authOrder, authOpenTextVars,
  authUnknownTextVars, authUnheldTexts, authvarDomain
}
import types.effect_rows.{Atom(..), atomAuth, atomKey}
import frontend.ast.{Loc(..)}
import support.util.{anyList, isNonEmptyL, reverseL, splitOnChar}
import list.{findMap}
import support.ordmap.{omInsert, omKeys, omLookup}

-- [cell] has taken [lower] as a bound.  Where [cell] is a path or a program
-- variable and [lower] names a text variable not known when it was solved
-- (`authUnknownTextVars`), what it took is its domain's top (`authInOrder`),
-- and the bound the text would have given once known is not kept.  The module
-- keeps each such place once, with the binding
-- [fn] it is in: its scope decides whether to warn of it when it closes
-- (`settleWholeLabelReads`, compiler/types/tc_effects.mdk), and a refusal of
-- a whole label of that order points at one (`wholeLabelCause`).
export
keepWholeLabelRead : ModuleCtx ->
  String ->
  Option Loc ->
  Ref Authvar ->
  Authority ->
  Unit
keepWholeLabelRead mctx fn at cell lower =
  if isNonEmptyL (authUnknownTextVars (authvarDomain cell) lower) then
    keepReadAt mctx (readingOf fn at cell)

-- [cell], a pattern-ranging variable whose binder writes [domain], has taken
-- a text of [lower] that no pattern holds where a path is compared, and
-- stands for its domain's top (`patternAbove`,
-- compiler/types/effect_authority.mdk).  The place is kept as a reading is,
-- with the reason and the label.
export
keepUnheldRead : ModuleCtx ->
  String ->
  Option Loc ->
  Ref Authvar ->
  Authority ->
  String ->
  Unit
keepUnheldRead mctx fn at cell lower domain =
  let refusal =
    findMap
      (pair => authorityPathRefusal (fst pair) (snd pair))
      (authUnheldTexts lower)
  let read = readingOf fn at cell
  match refusal
    Some why => keepReadAt mctx { read |
      wrWhy = Some why,
      wrLabel = binderLabelName domain,
    }
    None => ()

-- The label a binder's written domain names (` @Store*` names `Store`), and
-- none where it writes anything else.
binderLabelName : String -> String
binderLabelName domain = match reverseL (splitOnChar '@' domain)
  written :: _ :: _ => match splitOnChar '*' written
    name :: _ if plainWord name => name
    _ => ""
  _ => ""

plainWord : String -> Bool
plainWord s = match (splitOnChar ' ' s, splitOnChar '"' s)
  ([_], [_]) => True
  _ => False

-- Two qualifiers are about to be made one authority, [upper] above [lower]
-- for this half.  Variables of two orders that bound each other each take
-- their own top (`linkCycle`, compiler/types/effect_solver.mdk), which leaves
-- no open text variable for the solve to find afterwards, so the place is
-- kept now and is a reading once the variable has taken its top
-- (`readConfirmed`).
export
keepWholeLabelCandidate : ModuleCtx -> Authority -> Authority -> Unit
keepWholeLabelCandidate mctx (AVar cell) lower
  | isNonEmptyL (authOpenTextVars (authvarDomain cell) lower) =
    let read = readingOf mctx.mcCells.currentFn.value mctx.mcLoc cell
    keepReadAt mctx { read | wrAwaited = Some cell }
keepWholeLabelCandidate _ _ _ = ()

-- A reading at [at] in the binding [fn] of a variable of [cell]'s domain, as
-- the solve finds one for a text not known.
readingOf : String -> Option Loc -> Ref Authvar -> WholeLabelRead
readingOf fn at cell = WholeLabelRead {
  wrFn = fn,
  wrOrder = orderKey (authvarDomain cell),
  wrLabel = "",
  wrWhy = None,
  wrLoc = at,
  wrDeclared = None,
  wrAwaited = None,
}

-- A place the solve found replaces one still waiting on its variable there.
keepReadAt : ModuleCtx -> WholeLabelRead -> Unit
keepReadAt mctx read =
  let (open, reads) = mctx.mcCells.wholeLabelReads.value
  let key = locKey read.wrLoc
  match (omLookup key reads, read.wrAwaited)
    (None, _) =>
      mctx.mcCells.wholeLabelReads := (key :: open, omInsert key read reads)
    (Some held, None) if isSome held.wrAwaited =>
      mctx.mcCells.wholeLabelReads := (open, omInsert key read reads)
    _ => ()

-- Whether a kept place is a reading: one the solve found is, and one kept
-- where two qualifiers were equated is once its variable has taken its
-- domain's top, and is not if it took anything else.  None while that
-- variable is unsolved.
export
readConfirmed : WholeLabelRead -> Option Bool
readConfirmed read = match read.wrAwaited
  None => Some True
  Some cell => match authNorm (AVar cell)
    AVar _ => None
    solved => Some (authIsTop solved)

-- The help for a refusal, in the binding [fn], of a path or a program label
-- performed whole, when a text authority still open was read as a whole label
-- of that order in the module: a reading in a binding named [fn], else the
-- one on the earliest line among the bindings with no written type, whose
-- warning text output does not show beside an error.  A reading in another
-- binding whose type is written is that type's to answer for.  Empty when
-- there is none.
export
wholeLabelCause : ModuleCtx -> String -> List Atom -> String
wholeLabelCause mctx fn escaping =
  let wholes = filter (atom => authIsTop (atomAuth atom)) escaping
  let names read atom =
    authOrder (atomAuth atom) == Some read.wrOrder
      && (read.wrLabel == "" || labelKeyName (atomKey atom) == read.wrLabel)
  let about read =
    readConfirmed read == Some True && anyList (names read) wholes
  let (_, table) = mctx.mcCells.wholeLabelReads.value
  let reads =
    filter about (filterMap (key => omLookup key table) (omKeys table))
  let chosen = match find (read => read.wrFn == fn) reads
    None =>
      fold
        earlierRead
        None
        (filter (read => read.wrDeclared /= Some True) reads)
    own => own
  match chosen
    Some read => match read.wrWhy
      Some why => authorityUnheldCause read.wrFn why read.wrLoc
      None => authorityWholeLabelCause read.wrFn read.wrOrder read.wrLoc
    None => ""

earlierRead : Option WholeLabelRead -> WholeLabelRead -> Option WholeLabelRead
earlierRead None read = Some read
earlierRead (Some best) read = if lineOf read < lineOf best then Some read else Some best
  where
    lineOf r = match r.wrLoc
      Some (Loc _ line _ _ _) => line
      None => 0

-- A label's name from its key (`labelKey`), without the defining module.
export
labelKeyName : String -> String
labelKeyName key = match reverseL (splitOnChar ':' key)
  last :: _ => last
  [] => key
# DESUGAR
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "authorityWholeLabelCause" false) (mem "authorityUnheldCause" false) (mem "locKey" false) (mem "authorityPathRefusal" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "WholeLabelRead" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authIsTop" false) (mem "authNorm" false) (mem "authOrder" false) (mem "authOpenTextVars" false) (mem "authUnknownTextVars" false) (mem "authUnheldTexts" false) (mem "authvarDomain" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "atomAuth" false) (mem "atomKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "isNonEmptyL" false) (mem "reverseL" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DTypeSig true "keepWholeLabelRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "keepWholeLabelRead" ((PVar "mctx") (PVar "fn") (PVar "at") (PVar "cell") (PVar "lower")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authUnknownTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "lower"))) (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (EApp (EApp (EApp (EVar "readingOf") (EVar "fn")) (EVar "at")) (EVar "cell"))) (ELit LUnit)))
(DTypeSig true "keepUnheldRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "keepUnheldRead" ((PVar "mctx") (PVar "fn") (PVar "at") (PVar "cell") (PVar "lower") (PVar "domain")) (EBlock (DoLet false false (PVar "refusal") (EApp (EApp (EVar "findMap") (ELam ((PVar "pair")) (EApp (EApp (EVar "authorityPathRefusal") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EVar "authUnheldTexts") (EVar "lower")))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readingOf") (EVar "fn")) (EVar "at")) (EVar "cell"))) (DoExpr (EMatch (EVar "refusal") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (ERecordUpdate (EVar "read") ((fa "wrWhy" (EApp (EVar "Some") (EVar "why"))) (fa "wrLabel" (EApp (EVar "binderLabelName") (EVar "domain"))))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "binderLabelName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binderLabelName" ((PVar "domain")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "@"))) (EVar "domain"))) (arm (PCons (PVar "written") (PCons PWild PWild)) () (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "*"))) (EVar "written")) (arm (PCons (PVar "name") PWild) ((GBool (EApp (EVar "plainWord") (EVar "name")))) (EVar "name")) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "plainWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "plainWord" ((PVar "s")) (EMatch (ETuple (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "s")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\""))) (EVar "s"))) (arm (PTuple (PList PWild) (PList PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "keepWholeLabelCandidate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "keepWholeLabelCandidate" ((PVar "mctx") (PCon "AVar" (PVar "cell")) (PVar "lower")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authOpenTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "lower"))) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readingOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "cell"))) (DoExpr (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (ERecordUpdate (EVar "read") ((fa "wrAwaited" (EApp (EVar "Some") (EVar "cell")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "keepWholeLabelCandidate" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "readingOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "WholeLabelRead")))))
(DFunDef false "readingOf" ((PVar "fn") (PVar "at") (PVar "cell")) (ERecordCreate "WholeLabelRead" ((fa "wrFn" (EVar "fn")) (fa "wrOrder" (EApp (EVar "orderKey") (EApp (EVar "authvarDomain") (EVar "cell")))) (fa "wrLabel" (ELit (LString ""))) (fa "wrWhy" (EVar "None")) (fa "wrLoc" (EVar "at")) (fa "wrDeclared" (EVar "None")) (fa "wrAwaited" (EVar "None")))))
(DTypeSig false "keepReadAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WholeLabelRead") (TyCon "Unit"))))
(DFunDef false "keepReadAt" ((PVar "mctx") (PVar "read")) (EBlock (DoLet false false (PTuple (PVar "open") (PVar "reads")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false false (PVar "key") (EApp (EVar "locKey") (EFieldAccess (EVar "read") "wrLoc"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "reads")) (EFieldAccess (EVar "read") "wrAwaited")) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EBinOp "::" (EVar "key") (EVar "open")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "read")) (EVar "reads"))))) (arm (PTuple (PCon "Some" (PVar "held")) (PCon "None")) ((GBool (EApp (EVar "isSome") (EFieldAccess (EVar "held") "wrAwaited")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EVar "open") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "read")) (EVar "reads"))))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "readConfirmed" (TyFun (TyCon "WholeLabelRead") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "readConfirmed" ((PVar "read")) (EMatch (EFieldAccess (EVar "read") "wrAwaited") (arm (PCon "None") () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "Some" (PVar "cell")) () (EMatch (EApp (EVar "authNorm") (EApp (EVar "AVar") (EVar "cell"))) (arm (PCon "AVar" PWild) () (EVar "None")) (arm (PVar "solved") () (EApp (EVar "Some") (EApp (EVar "authIsTop") (EVar "solved"))))))))
(DTypeSig true "wholeLabelCause" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "wholeLabelCause" ((PVar "mctx") (PVar "fn") (PVar "escaping")) (EBlock (DoLet false false (PVar "wholes") (EApp (EApp (EVar "filter") (ELam ((PVar "atom")) (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom"))))) (EVar "escaping"))) (DoLet false true (PVar "names") (ELam ((PVar "read")) (ELam ((PVar "atom")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "authOrder") (EApp (EVar "atomAuth") (EVar "atom"))) (EApp (EVar "Some") (EFieldAccess (EVar "read") "wrOrder"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "read") "wrLabel") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "labelKeyName") (EApp (EVar "atomKey") (EVar "atom"))) (EFieldAccess (EVar "read") "wrLabel"))))))) (DoLet false true (PVar "about") (ELam ((PVar "read")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "readConfirmed") (EVar "read")) (EApp (EVar "Some") (EVar "True"))) (EApp (EApp (EVar "anyList") (EApp (EVar "names") (EVar "read"))) (EVar "wholes"))))) (DoLet false false (PTuple PWild (PVar "table")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false false (PVar "reads") (EApp (EApp (EVar "filter") (EVar "about")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "table")))) (EApp (EVar "omKeys") (EVar "table"))))) (DoLet false false (PVar "chosen") (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "read")) (EBinOp "==" (EFieldAccess (EVar "read") "wrFn") (EVar "fn")))) (EVar "reads")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "fold") (EVar "earlierRead")) (EVar "None")) (EApp (EApp (EVar "filter") (ELam ((PVar "read")) (EBinOp "/=" (EFieldAccess (EVar "read") "wrDeclared") (EApp (EVar "Some") (EVar "True"))))) (EVar "reads")))) (arm (PVar "own") () (EVar "own")))) (DoExpr (EMatch (EVar "chosen") (arm (PCon "Some" (PVar "read")) () (EMatch (EFieldAccess (EVar "read") "wrWhy") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EVar "authorityUnheldCause") (EFieldAccess (EVar "read") "wrFn")) (EVar "why")) (EFieldAccess (EVar "read") "wrLoc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "authorityWholeLabelCause") (EFieldAccess (EVar "read") "wrFn")) (EFieldAccess (EVar "read") "wrOrder")) (EFieldAccess (EVar "read") "wrLoc"))))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig false "earlierRead" (TyFun (TyApp (TyCon "Option") (TyCon "WholeLabelRead")) (TyFun (TyCon "WholeLabelRead") (TyApp (TyCon "Option") (TyCon "WholeLabelRead")))))
(DFunDef false "earlierRead" ((PCon "None") (PVar "read")) (EApp (EVar "Some") (EVar "read")))
(DFunDef false "earlierRead" ((PCon "Some" (PVar "best")) (PVar "read")) (ELetGroup ((lgb "lineOf" (clause ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "wrLoc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EVar "line")) (arm (PCon "None") () (ELit (LInt 0))))))) (EIf (EBinOp "<" (EApp (EVar "lineOf") (EVar "read")) (EApp (EVar "lineOf") (EVar "best"))) (EApp (EVar "Some") (EVar "read")) (EApp (EVar "Some") (EVar "best")))))
(DTypeSig true "labelKeyName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "labelKeyName" ((PVar "key")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar ":"))) (EVar "key"))) (arm (PCons (PVar "last") PWild) () (EVar "last")) (arm (PList) () (EVar "key"))))
# MARK
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "authorityWholeLabelCause" false) (mem "authorityUnheldCause" false) (mem "locKey" false) (mem "authorityPathRefusal" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "WholeLabelRead" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authIsTop" false) (mem "authNorm" false) (mem "authOrder" false) (mem "authOpenTextVars" false) (mem "authUnknownTextVars" false) (mem "authUnheldTexts" false) (mem "authvarDomain" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "atomAuth" false) (mem "atomKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "isNonEmptyL" false) (mem "reverseL" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DTypeSig true "keepWholeLabelRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "keepWholeLabelRead" ((PVar "mctx") (PVar "fn") (PVar "at") (PVar "cell") (PVar "lower")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authUnknownTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "lower"))) (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (EApp (EApp (EApp (EVar "readingOf") (EVar "fn")) (EVar "at")) (EVar "cell"))) (ELit LUnit)))
(DTypeSig true "keepUnheldRead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "keepUnheldRead" ((PVar "mctx") (PVar "fn") (PVar "at") (PVar "cell") (PVar "lower") (PVar "domain")) (EBlock (DoLet false false (PVar "refusal") (EApp (EApp (EVar "findMap") (ELam ((PVar "pair")) (EApp (EApp (EVar "authorityPathRefusal") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EVar "authUnheldTexts") (EVar "lower")))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readingOf") (EVar "fn")) (EVar "at")) (EVar "cell"))) (DoExpr (EMatch (EVar "refusal") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (ERecordUpdate (EVar "read") ((fa "wrWhy" (EApp (EVar "Some") (EVar "why"))) (fa "wrLabel" (EApp (EVar "binderLabelName") (EVar "domain"))))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "binderLabelName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binderLabelName" ((PVar "domain")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "@"))) (EVar "domain"))) (arm (PCons (PVar "written") (PCons PWild PWild)) () (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "*"))) (EVar "written")) (arm (PCons (PVar "name") PWild) ((GBool (EApp (EVar "plainWord") (EVar "name")))) (EVar "name")) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "plainWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "plainWord" ((PVar "s")) (EMatch (ETuple (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "s")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\""))) (EVar "s"))) (arm (PTuple (PList PWild) (PList PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "keepWholeLabelCandidate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "keepWholeLabelCandidate" ((PVar "mctx") (PCon "AVar" (PVar "cell")) (PVar "lower")) (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "authOpenTextVars") (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "lower"))) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EVar "readingOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "cell"))) (DoExpr (EApp (EApp (EVar "keepReadAt") (EVar "mctx")) (ERecordUpdate (EVar "read") ((fa "wrAwaited" (EApp (EVar "Some") (EVar "cell")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "keepWholeLabelCandidate" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "readingOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "WholeLabelRead")))))
(DFunDef false "readingOf" ((PVar "fn") (PVar "at") (PVar "cell")) (ERecordCreate "WholeLabelRead" ((fa "wrFn" (EVar "fn")) (fa "wrOrder" (EApp (EVar "orderKey") (EApp (EVar "authvarDomain") (EVar "cell")))) (fa "wrLabel" (ELit (LString ""))) (fa "wrWhy" (EVar "None")) (fa "wrLoc" (EVar "at")) (fa "wrDeclared" (EVar "None")) (fa "wrAwaited" (EVar "None")))))
(DTypeSig false "keepReadAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "WholeLabelRead") (TyCon "Unit"))))
(DFunDef false "keepReadAt" ((PVar "mctx") (PVar "read")) (EBlock (DoLet false false (PTuple (PVar "open") (PVar "reads")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false false (PVar "key") (EApp (EVar "locKey") (EFieldAccess (EVar "read") "wrLoc"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "reads")) (EFieldAccess (EVar "read") "wrAwaited")) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EBinOp "::" (EVar "key") (EVar "open")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "read")) (EVar "reads"))))) (arm (PTuple (PCon "Some" (PVar "held")) (PCon "None")) ((GBool (EApp (EVar "isSome") (EFieldAccess (EVar "held") "wrAwaited")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads")) (ETuple (EVar "open") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "read")) (EVar "reads"))))) (arm PWild () (ELit LUnit))))))
(DTypeSig true "readConfirmed" (TyFun (TyCon "WholeLabelRead") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "readConfirmed" ((PVar "read")) (EMatch (EFieldAccess (EVar "read") "wrAwaited") (arm (PCon "None") () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "Some" (PVar "cell")) () (EMatch (EApp (EVar "authNorm") (EApp (EVar "AVar") (EVar "cell"))) (arm (PCon "AVar" PWild) () (EVar "None")) (arm (PVar "solved") () (EApp (EVar "Some") (EApp (EVar "authIsTop") (EVar "solved"))))))))
(DTypeSig true "wholeLabelCause" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "wholeLabelCause" ((PVar "mctx") (PVar "fn") (PVar "escaping")) (EBlock (DoLet false false (PVar "wholes") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "atom")) (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom"))))) (EVar "escaping"))) (DoLet false true (PVar "names") (ELam ((PVar "read")) (ELam ((PVar "atom")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "authOrder") (EApp (EVar "atomAuth") (EVar "atom"))) (EApp (EVar "Some") (EFieldAccess (EVar "read") "wrOrder"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "read") "wrLabel") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "labelKeyName") (EApp (EVar "atomKey") (EVar "atom"))) (EFieldAccess (EVar "read") "wrLabel"))))))) (DoLet false true (PVar "about") (ELam ((PVar "read")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "readConfirmed") (EVar "read")) (EApp (EVar "Some") (EVar "True"))) (EApp (EApp (EVar "anyList") (EApp (EVar "names") (EVar "read"))) (EVar "wholes"))))) (DoLet false false (PTuple PWild (PVar "table")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "wholeLabelReads") "value")) (DoLet false false (PVar "reads") (EApp (EApp (EMethodRef "filter") (EVar "about")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "table")))) (EApp (EVar "omKeys") (EVar "table"))))) (DoLet false false (PVar "chosen") (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "read")) (EBinOp "==" (EFieldAccess (EVar "read") "wrFn") (EVar "fn")))) (EVar "reads")) (arm (PCon "None") () (EApp (EApp (EApp (EMethodRef "fold") (EVar "earlierRead")) (EVar "None")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "read")) (EBinOp "/=" (EFieldAccess (EVar "read") "wrDeclared") (EApp (EVar "Some") (EVar "True"))))) (EVar "reads")))) (arm (PVar "own") () (EVar "own")))) (DoExpr (EMatch (EVar "chosen") (arm (PCon "Some" (PVar "read")) () (EMatch (EFieldAccess (EVar "read") "wrWhy") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EVar "authorityUnheldCause") (EFieldAccess (EVar "read") "wrFn")) (EVar "why")) (EFieldAccess (EVar "read") "wrLoc"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "authorityWholeLabelCause") (EFieldAccess (EVar "read") "wrFn")) (EFieldAccess (EVar "read") "wrOrder")) (EFieldAccess (EVar "read") "wrLoc"))))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig false "earlierRead" (TyFun (TyApp (TyCon "Option") (TyCon "WholeLabelRead")) (TyFun (TyCon "WholeLabelRead") (TyApp (TyCon "Option") (TyCon "WholeLabelRead")))))
(DFunDef false "earlierRead" ((PCon "None") (PVar "read")) (EApp (EVar "Some") (EVar "read")))
(DFunDef false "earlierRead" ((PCon "Some" (PVar "best")) (PVar "read")) (ELetGroup ((lgb "lineOf" (clause ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "wrLoc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EVar "line")) (arm (PCon "None") () (ELit (LInt 0))))))) (EIf (EBinOp "<" (EApp (EVar "lineOf") (EVar "read")) (EApp (EVar "lineOf") (EVar "best"))) (EApp (EVar "Some") (EVar "read")) (EApp (EVar "Some") (EVar "best")))))
(DTypeSig true "labelKeyName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "labelKeyName" ((PVar "key")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar ":"))) (EVar "key"))) (arm (PCons (PVar "last") PWild) () (EVar "last")) (arm (PList) () (EVar "key"))))
