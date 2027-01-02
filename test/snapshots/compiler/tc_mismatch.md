# META
source_lines=323
stages=DESUGAR,MARK
# SOURCE
-- tc_mismatch: the report of two types that do not unify: where it stands, what the argument or
-- the imported callee adds to it, the constrained function applied to one argument too many, and
-- the report of a `do` block whose steps disagree.  Text that needs no checker context is
-- `tc_diag_text`'s.
--
-- Closure rule: this module may not import `tc_unify` or a module above it.

import types.tc_diag_text.{
  builtinHeadIs, constrainedApplicationText, deferRequiresMonadMsg,
  doRequiresMonadMsg, unitTwinText, elselessIfHelp, appendsNumber,
  interpolateHelp, mismatchSides, sameSpellingHint, shapeMismatchHint,
  functionValueHint, typeMismatchMsg
}
import types.tc_types.{ArgumentRead(..), DynCtx(..), DoCtx, ModuleCtx}
import types.tc_diag.{
  firstTupleCallHint, pushTypeError, pushTypeErrorOncePerExpr,
  recordOncePerBindingAs, recordTypeError, typeScopeHere
}
import types.tc_state.{dynAtIfSome, wAll}
import types.tc_mono.{
  clashes, headTyconNameMono, monoIsApp, peelQual, sameRootId, spineArgs,
  spineHead, tyvarId
}
import types.tc_env.{declTopFnNames}
import types.tc_held.{JoinContext(..)}
import types.tc_vars.{poisonMismatchVars}
import support.diag_codes.{DiagCode(..)}
import frontend.ast_walk.{firstExprLoc}
import types.repr.{Mono(..), normalize, ppMono, tupleTagArity}
import list.{indexed, zip}
import frontend.ast.{
  Decl(..), Loc(..), UsePath(..), useMemberLocal, useMemberOrigin
}
import types.publish.{
  ArgumentPlace(..), Behind(..), Clash(..), TcDiag(..), frozenClash
}
import support.util.{anyList, dedup, orElseOpt, splitOnChar}
import support.ordmap.{omHasKey, omLookup}

export
typeMismatch : DynCtx -> Mono -> Mono -> Unit
typeMismatch dyn a b =
  poisonMismatchVars dyn.dcModule a b
  typeMismatchReport (blamedDyn dyn a b) a b

-- The context a mismatch of [a] and [b] is reported in.  One of a pattern with the
-- type it meets is at that part of the pattern, and is no do-chain's monad.
blamedDyn : DynCtx -> Mono -> Mono -> DynCtx
blamedDyn dyn a b = match dyn.dcBlame
  None => dyn
  Some place => dynAtIfSome (place a b) { dyn | dcDo = None }

-- The do-chain a mismatch is blamed on: none once a report has been made for it.
activeDo : DynCtx -> Option DoCtx
activeDo dyn = do
  doCtx <- dyn.dcDo
  if doCtx.doReported.value then None else Some doCtx

mismatchHere : ModuleCtx -> Mono -> Mono -> String
mismatchHere mctx a b = typeMismatchMsg (typeScopeHere mctx) a b

typeMismatchReport : DynCtx -> Mono -> Mono -> Unit
typeMismatchReport dyn a b = match dyn.dcMethodMismatch
  Some mname =>
    let (declared, written) = mismatchSides (typeScopeHere dyn.dcModule) a b
    pushTypeError
      dyn.dcModule
      TMethodMismatch
      "method `\{mname}` has type \{written} but its interface declares \{declared}"
  None => match dyn.dcForeignCall
    Some (help, fix) => pushMismatchOncePerExpr dyn a b (Some help) fix
    None => typeMismatchReportJoin dyn a b

-- A mismatch inside the join of an `if` with no `else` branch is that `if`'s
-- missing branch: the branch is `()`, so the `then` branch must be Unit too.
-- Outside a do-lowered chain, a variable applied to arguments against a type
-- with no application to fill it names the interface that variable stands for.
typeMismatchReportJoin : DynCtx -> Mono -> Mono -> Unit
typeMismatchReportJoin dyn a b = match dyn.dcJoin
  Some JoinElselessIf =>
    pushMismatchOncePerExpr dyn a b (Some elselessIfHelp) None
  Some JoinAppend if appendsNumber a b =>
    pushMismatchOncePerExpr dyn a b (Some interpolateHelp) None
  _ => match (activeDo dyn, constrainedApplicationHelp dyn a b)
    (None, Some help) => pushMismatchOncePerExpr dyn a b (Some help) None
    _ => typeMismatchReportRest dyn a b

-- One side is an unsolved variable applied to arguments (`m Unit`), the other a
-- type with no application for that variable to take (`Unit`, an arrow).  Such
-- a pair can only fail.  When the variable carries interface obligations, the
-- applied side is a value of a type implementing them and the other side is
-- not.  `unify` has no expected/actual role, and the same pair arises with the
-- applied side on either, so the text names neither side as the position.
constrainedApplicationHelp : DynCtx -> Mono -> Mono -> Option String
constrainedApplicationHelp dyn a b =
  let mctx = dyn.dcModule
  map
    ((app, plain, ifaces) =>
      let (applied, bare) = mismatchSides (typeScopeHere mctx) app plain
      let twin =
        if builtinHeadIs "Unit" plain then
          andThen dyn.dcCallee unitTwinText
        else
          None
      optionOrElse (_ => constrainedApplicationText applied bare ifaces) twin)
    (orElseOpt (appliedVarIfaces mctx a b) (appliedVarIfaces mctx b a))

appliedVarIfaces : ModuleCtx -> Mono -> Mono -> Option (Mono, Mono, List String)
appliedVarIfaces mctx app plain = match (normalize app, normalize plain)
  (TApp _ _, TApp _ _) => None
  (TApp _ _, _) => match normalize (spineHead app)
    TVar cell => match ifacesConstrainingVar mctx (tyvarId cell)
      [] => None
      ifaces => Some (app, plain, ifaces)
    _ => None
  _ => None

-- The interfaces a pending call or impl obligation places on the variable
-- whose union-find root is [id], in first-recorded order, without repeats.
ifacesConstrainingVar : ModuleCtx -> Int -> List String
ifacesConstrainingVar mctx id =
  let pending = wAll mctx.mcCells.obls ++ wAll mctx.mcCells.implObls
  let onVar = filter (o => anyList (sameRootId id) o.pred.args) pending
  dedup (map (o => o.pred.iface.irName) onVar)

-- Each mismatch is reported at its own site, with or without a help line, so two
-- calls that clash the same way are two diagnostics.
typeMismatchReportRest : DynCtx -> Mono -> Mono -> Unit
typeMismatchReportRest dyn a b = match activeDo dyn
  Some doCtx => typeMismatchInDo dyn a b doCtx
  None => match firstTupleCallHint dyn.dcModule [a, b]
    -- P0-16: one side is a tuple-call residual (e.g. `z : Int; z = add(1, 2)`
    -- → `Type mismatch: Int vs (a, b) -> (a, b)`) — append the call-syntax hint.
    Some (help, fix) => pushMismatchOncePerExpr dyn a b (Some help) fix
    None =>
      match sameSpellingHint dyn.dcModule.mcCells.currentModuleRef.value a b
        Some help => pushMismatch dyn a b None (Some help)
        None =>
          let help =
            orElseOpt
              (shapeMismatchHint a b)
              (orElseOpt (importedCalleeHelp dyn) (functionValueHint a b))
          pushMismatch dyn a b (argumentNote dyn a b) help

-- Reports that [a], the type wanted, and [b] are not one, once for each binding, place
-- and pair of types.  A [note] follows the two types in the message.
pushMismatch : DynCtx -> Mono -> Mono -> Option String -> Option String -> Unit
pushMismatch dyn a b note help =
  let clause = option "" (n => "; \{n}") note
  recordOncePerBindingAs
    dyn.dcModule
    (mismatchHere dyn.dcModule a b)
    (mismatchDiag dyn a b clause help None)

-- The same, once for each expression.
pushMismatchOncePerExpr : DynCtx ->
  Mono ->
  Mono ->
  Option String ->
  Option (Loc, String) ->
  Unit
pushMismatchOncePerExpr dyn a b help fix =
  pushTypeErrorOncePerExpr dyn.dcModule (mismatchDiag dyn a b "" help fix)

mismatchDiag : DynCtx ->
  Mono ->
  Mono ->
  String ->
  Option String ->
  Option (Loc, String) ->
  TcDiag
mismatchDiag dyn a b clause help fix =
  let place = match dyn.dcArgument
    Some (WholeArgument call slot arg) if not
      (generatedHead dyn.dcCallee) => Some ArgumentPlace {
      apCall = firstExprLoc call,
      apWanted = slot,
      apGiven = arg,
    }
    _ => None
  TcDiag
    TTypeMismatch
    1
    dyn.dcModule.mcLoc
    "\{mismatchHere dyn.dcModule a b}\{clause}"
    help
    fix
    (TcClash (frozenClash (Mismatched a b place)))

-- The mismatch is inside an argument and the slot it fills: the pair reported is
-- a part of each (`List` and `Array`), which does not say what the argument is.
-- Silent when the pair is the two whole types, which the head already names,
-- and at a head desugar wrote, whose argument is not one the program wrote.
argumentNote : DynCtx -> Mono -> Mono -> Option String
argumentNote dyn a b = match dyn.dcArgument
  Some (WholeArgument _ slot arg) =>
    let whole = (ppMono slot, ppMono arg)
    let part = (ppMono a, ppMono b)
    if generatedHead dyn.dcCallee
      || whole == part
      || whole == (snd part, fst part) then
      None
    else
      let (takes, given) = mismatchSides (typeScopeHere dyn.dcModule) slot arg
      Some (argumentText dyn.dcCallee takes given)
  -- A part of an argument, held to its slot before the argument has a type.
  Some (PartOfArgument slot) =>
    let takes = ppMono slot
    if generatedHead dyn.dcCallee || takes == ppMono a || takes == ppMono b then
      None
    else
      Some (argumentPartText dyn.dcCallee takes)
  Some (ReturnedValue declared given) => returnedNote dyn a b declared given
  None => None

-- The mismatch is inside a tuple returned where another is expected: which component it
-- is in, and the tuple expected.
returnedNote : DynCtx -> Mono -> Mono -> Mono -> Mono -> Option String
returnedNote dyn a b expected given =
  let (wanted, tuple) = returnedTypes expected given
  if isTuple wanted && isTuple tuple then
    let pair = (ppMono a, ppMono b)
    let isPair (x, y) =
      let there = (ppMono x, ppMono y)
      there == pair || there == (snd pair, fst pair)
    let whole = fst (mismatchSides (typeScopeHere dyn.dcModule) wanted tuple)
    zip (spineArgs wanted) (spineArgs tuple)
      |> indexed
      |> find ((_, (x, y)) => any isPair (clashes x y))
      |> map ((i, _) => componentText (i + 1) whole)
  else
    None

-- What the two types return under the arrows they share.
returnedTypes : Mono -> Mono -> (Mono, Mono)
returnedTypes a b = match (peelQual a, peelQual b)
  (TFun _ _ x, TFun _ _ y) => returnedTypes x y
  types => types

isTuple : Mono -> Bool
isTuple t = option False (isSome << tupleTagArity) (headTyconNameMono t)

componentText : Int -> String -> String
componentText i expected =
  "this is component \{intToString i} of the tuple, where `\{expected}` is expected"

-- Desugar's own references start with `$`, which no surface name can.
generatedHead : Option String -> Bool
generatedHead None = False
generatedHead (Some name) = match splitOnChar '$' name
  "" :: _ :: _ => True
  _ => False

argumentText : Option String -> String -> String -> String
argumentText (Some name) slot arg =
  "the argument is `\{arg}` where `\{name}` takes `\{slot}`"
argumentText None slot arg =
  "the argument is `\{arg}` where `\{slot}` is expected"

argumentPartText : Option String -> String -> String
argumentPartText (Some name) slot =
  "this is in an argument where `\{name}` takes `\{slot}`"
argumentPartText None slot =
  "this is in an argument where `\{slot}` is expected"

-- The mismatch is at an application whose head is a selectively imported stdlib
-- name: the import, not an unqualified `name` from some other module, chose the type.
-- Silent unless the written import is `import m.{name}` itself: not an alias, not a
-- wildcard, not shadowed by the module's own definition of `name`, and not a
-- user module (whose names are the author's own business).
importedCalleeHelp : DynCtx -> Option String
importedCalleeHelp dyn = do
  name <- dyn.dcCallee
  let cells = dyn.dcModule.mcCells
  let decls = match cells.methodScopeCtxRef.value
    Some (ds, _, _) => ds
    None => []
  let plain =
    omLookup name cells.currentImportOriginsRef.value == Some name
      && importsByName name decls
      && not (elem name (declTopFnNames decls))
  let owned = dyn.dcModule.mcGraph.config.value.tcStdlibOwned
  match omLookup name cells.currentImportDefinersRef.value
    Some mid if plain && omHasKey mid owned =>
      Some
        "`\{name}` here is `\{mid}.\{name}` (selectively imported from `\{mid}`); an unqualified `\{name}` from any other module needs its own import"
    _ => None

-- Some `import m.{..}` of [decls] lists [name] with no alias.
importsByName : String -> List Decl -> Bool
importsByName name decls = any (importDeclNames name) decls

importDeclNames : String -> Decl -> Bool
importDeclNames name (DAttrib _ d) = importDeclNames name d
importDeclNames name (DUse _ (UseGroup _ ms) _) =
  any (m => useMemberOrigin m == name && useMemberLocal m == name) ms
importDeclNames _ _ = False

-- a mismatch inside a do-lowered chain: if it is the monad-shape (`m b`) vs
-- non-monad obligation, retarget to the tailored "do requires a monad" error;
-- otherwise fall back to the plain mismatch (the loc stays the do-block's).
typeMismatchInDo : DynCtx -> Mono -> Mono -> DoCtx -> Unit
typeMismatchInDo dyn a b doCtx
  | monoIsApp (normalize a) /= monoIsApp (normalize b) =
    recordDoMonadError dyn.dcModule doCtx
  | otherwise = pushMismatch dyn a b None None

-- This push site routes through `recordTypeError` like every other push, so this
-- path's detection reaches the counter too.  (The counter is not equal to the
-- list-length delta: see `recordTypeError`.)
recordDoMonadError : ModuleCtx -> DoCtx -> Unit
recordDoMonadError mctx doCtx =
  doCtx.doReported := True
  recordTypeError
    mctx
    (TcDiag
      TDoNotMonad
      1
      (Some doCtx.doLoc)
      (if doCtx.doDeferred then deferRequiresMonadMsg else doRequiresMonadMsg)
      None
      None
      TcAlone)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "builtinHeadIs" false) (mem "constrainedApplicationText" false) (mem "deferRequiresMonadMsg" false) (mem "doRequiresMonadMsg" false) (mem "unitTwinText" false) (mem "elselessIfHelp" false) (mem "appendsNumber" false) (mem "interpolateHelp" false) (mem "mismatchSides" false) (mem "sameSpellingHint" false) (mem "shapeMismatchHint" false) (mem "functionValueHint" false) (mem "typeMismatchMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ArgumentRead" true) (mem "DynCtx" true) (mem "DoCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "firstTupleCallHint" false) (mem "pushTypeError" false) (mem "pushTypeErrorOncePerExpr" false) (mem "recordOncePerBindingAs" false) (mem "recordTypeError" false) (mem "typeScopeHere" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "wAll" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "clashes" false) (mem "headTyconNameMono" false) (mem "monoIsApp" false) (mem "peelQual" false) (mem "sameRootId" false) (mem "spineArgs" false) (mem "spineHead" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "declTopFnNames" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "poisonMismatchVars" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false) (mem "ppMono" false) (mem "tupleTagArity" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "zip" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "UsePath" true) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ArgumentPlace" true) (mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "dedup" false) (mem "orElseOpt" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omLookup" false))))
(DTypeSig true "typeMismatch" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatch" ((PVar "dyn") (PVar "a") (PVar "b")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "typeMismatchReport") (EApp (EApp (EApp (EVar "blamedDyn") (EVar "dyn")) (EVar "a")) (EVar "b"))) (EVar "a")) (EVar "b")))))
(DTypeSig false "blamedDyn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "DynCtx")))))
(DFunDef false "blamedDyn" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcBlame") (arm (PCon "None") () (EVar "dyn")) (arm (PCon "Some" (PVar "place")) () (EApp (EApp (EVar "dynAtIfSome") (EApp (EApp (EVar "place") (EVar "a")) (EVar "b"))) (ERecordUpdate (EVar "dyn") ((fa "dcDo" (EVar "None"))))))))
(DTypeSig false "activeDo" (TyFun (TyCon "DynCtx") (TyApp (TyCon "Option") (TyCon "DoCtx"))))
(DFunDef false "activeDo" ((PVar "dyn")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "dyn") "dcDo")) (ELam ((PVar "doCtx")) (EIf (EFieldAccess (EFieldAccess (EVar "doCtx") "doReported") "value") (EVar "None") (EApp (EVar "Some") (EVar "doCtx"))))))
(DTypeSig false "mismatchHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "mismatchHere" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "typeMismatchMsg") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "a")) (EVar "b")))
(DTypeSig false "typeMismatchReport" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReport" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcMethodMismatch") (arm (PCon "Some" (PVar "mname")) () (EBlock (DoLet false false (PTuple (PVar "declared") (PVar "written")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TMethodMismatch")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` has type "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString " but its interface declares "))) (EApp (EVar "$core.display") (EVar "declared"))) (ELit (LString ""))))))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "dyn") "dcForeignCall") (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typeMismatchReportJoin") (EVar "dyn")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "typeMismatchReportJoin" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReportJoin" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcJoin") (arm (PCon "Some" (PCon "JoinElselessIf")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "elselessIfHelp"))) (EVar "None"))) (arm (PCon "Some" (PCon "JoinAppend")) ((GBool (EApp (EApp (EVar "appendsNumber") (EVar "a")) (EVar "b")))) (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "interpolateHelp"))) (EVar "None"))) (arm PWild () (EMatch (ETuple (EApp (EVar "activeDo") (EVar "dyn")) (EApp (EApp (EApp (EVar "constrainedApplicationHelp") (EVar "dyn")) (EVar "a")) (EVar "b"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "help"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "None"))) (arm PWild () (EApp (EApp (EApp (EVar "typeMismatchReportRest") (EVar "dyn")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "constrainedApplicationHelp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constrainedApplicationHelp" ((PVar "dyn") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "app") (PVar "plain") (PVar "ifaces"))) (EBlock (DoLet false false (PTuple (PVar "applied") (PVar "bare")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "app")) (EVar "plain"))) (DoLet false false (PVar "twin") (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Unit"))) (EVar "plain")) (EApp (EApp (EVar "andThen") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "unitTwinText")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "constrainedApplicationText") (EVar "applied")) (EVar "bare")) (EVar "ifaces")))) (EVar "twin")))))) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EApp (EVar "appliedVarIfaces") (EVar "mctx")) (EVar "a")) (EVar "b"))) (EApp (EApp (EApp (EVar "appliedVarIfaces") (EVar "mctx")) (EVar "b")) (EVar "a")))))))
(DTypeSig false "appliedVarIfaces" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "Mono") (TyCon "Mono") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "appliedVarIfaces" ((PVar "mctx") (PVar "app") (PVar "plain")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "app")) (EApp (EVar "normalize") (EVar "plain"))) (arm (PTuple (PCon "TApp" PWild PWild) (PCon "TApp" PWild PWild)) () (EVar "None")) (arm (PTuple (PCon "TApp" PWild PWild) PWild) () (EMatch (EApp (EVar "normalize") (EApp (EVar "spineHead") (EVar "app"))) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EApp (EApp (EVar "ifacesConstrainingVar") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "cell"))) (arm (PList) () (EVar "None")) (arm (PVar "ifaces") () (EApp (EVar "Some") (ETuple (EVar "app") (EVar "plain") (EVar "ifaces")))))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ifacesConstrainingVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifacesConstrainingVar" ((PVar "mctx") (PVar "id")) (EBlock (DoLet false false (PVar "pending") (EBinOp "++" (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")))) (DoLet false false (PVar "onVar") (EApp (EApp (EVar "filter") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (EApp (EVar "sameRootId") (EVar "id"))) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")))) (EVar "pending"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName"))) (EVar "onVar"))))))
(DTypeSig false "typeMismatchReportRest" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReportRest" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EApp (EVar "activeDo") (EVar "dyn")) (arm (PCon "Some" (PVar "doCtx")) () (EApp (EApp (EApp (EApp (EVar "typeMismatchInDo") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "doCtx"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "firstTupleCallHint") (EFieldAccess (EVar "dyn") "dcModule")) (EListLit (EVar "a") (EVar "b"))) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "sameSpellingHint") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentModuleRef") "value")) (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "None")) (EApp (EVar "Some") (EVar "help")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "help") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "shapeMismatchHint") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "orElseOpt") (EApp (EVar "importedCalleeHelp") (EVar "dyn"))) (EApp (EApp (EVar "functionValueHint") (EVar "a")) (EVar "b"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EVar "argumentNote") (EVar "dyn")) (EVar "a")) (EVar "b"))) (EVar "help")))))))))))
(DTypeSig false "pushMismatch" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "pushMismatch" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "note") (PVar "help")) (EBlock (DoLet false false (PVar "clause") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EVar "note"))) (DoExpr (EApp (EApp (EApp (EVar "recordOncePerBindingAs") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "mismatchHere") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mismatchDiag") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "clause")) (EVar "help")) (EVar "None"))))))
(DTypeSig false "pushMismatchOncePerExpr" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Unit")))))))
(DFunDef false "pushMismatchOncePerExpr" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "help") (PVar "fix")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mismatchDiag") (EVar "dyn")) (EVar "a")) (EVar "b")) (ELit (LString ""))) (EVar "help")) (EVar "fix"))))
(DTypeSig false "mismatchDiag" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "TcDiag"))))))))
(DFunDef false "mismatchDiag" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "clause") (PVar "help") (PVar "fix")) (EBlock (DoLet false false (PVar "place") (EMatch (EFieldAccess (EVar "dyn") "dcArgument") (arm (PCon "Some" (PCon "WholeArgument" (PVar "call") (PVar "slot") (PVar "arg"))) ((GBool (EApp (EVar "not") (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee"))))) (EApp (EVar "Some") (ERecordCreate "ArgumentPlace" ((fa "apCall" (EApp (EVar "firstExprLoc") (EVar "call"))) (fa "apWanted" (EVar "slot")) (fa "apGiven" (EVar "arg")))))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "mismatchHere") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "clause"))) (ELit (LString "")))) (EVar "help")) (EVar "fix")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EApp (EVar "Mismatched") (EVar "a")) (EVar "b")) (EVar "place"))))))))
(DTypeSig false "argumentNote" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "argumentNote" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcArgument") (arm (PCon "Some" (PCon "WholeArgument" PWild (PVar "slot") (PVar "arg"))) () (EBlock (DoLet false false (PVar "whole") (ETuple (EApp (EVar "ppMono") (EVar "slot")) (EApp (EVar "ppMono") (EVar "arg")))) (DoLet false false (PVar "part") (ETuple (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee")) (EBinOp "==" (EVar "whole") (EVar "part"))) (EBinOp "==" (EVar "whole") (ETuple (EApp (EVar "snd") (EVar "part")) (EApp (EVar "fst") (EVar "part"))))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "takes") (PVar "given")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "slot")) (EVar "arg"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "argumentText") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "takes")) (EVar "given"))))))))) (arm (PCon "Some" (PCon "PartOfArgument" (PVar "slot"))) () (EBlock (DoLet false false (PVar "takes") (EApp (EVar "ppMono") (EVar "slot"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee")) (EBinOp "==" (EVar "takes") (EApp (EVar "ppMono") (EVar "a")))) (EBinOp "==" (EVar "takes") (EApp (EVar "ppMono") (EVar "b")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "argumentPartText") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "takes"))))))) (arm (PCon "Some" (PCon "ReturnedValue" (PVar "declared") (PVar "given"))) () (EApp (EApp (EApp (EApp (EApp (EVar "returnedNote") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "declared")) (EVar "given"))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "returnedNote" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "returnedNote" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "expected") (PVar "given")) (EBlock (DoLet false false (PTuple (PVar "wanted") (PVar "tuple")) (EApp (EApp (EVar "returnedTypes") (EVar "expected")) (EVar "given"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isTuple") (EVar "wanted")) (EApp (EVar "isTuple") (EVar "tuple"))) (EBlock (DoLet false false (PVar "pair") (ETuple (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b")))) (DoLet false true (PVar "isPair") (ELam ((PTuple (PVar "x") (PVar "y"))) (EBlock (DoLet false false (PVar "there") (ETuple (EApp (EVar "ppMono") (EVar "x")) (EApp (EVar "ppMono") (EVar "y")))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "there") (EVar "pair")) (EBinOp "==" (EVar "there") (ETuple (EApp (EVar "snd") (EVar "pair")) (EApp (EVar "fst") (EVar "pair"))))))))) (DoLet false false (PVar "whole") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "wanted")) (EVar "tuple")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EApp (EVar "spineArgs") (EVar "wanted"))) (EApp (EVar "spineArgs") (EVar "tuple"))) (EVar "indexed")) (EApp (EVar "find") (ELam ((PTuple PWild (PTuple (PVar "x") (PVar "y")))) (EApp (EApp (EVar "any") (EVar "isPair")) (EApp (EApp (EVar "clashes") (EVar "x")) (EVar "y")))))) (EApp (EVar "map") (ELam ((PTuple (PVar "i") PWild)) (EApp (EApp (EVar "componentText") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "whole"))))))) (EVar "None")))))
(DTypeSig false "returnedTypes" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "returnedTypes" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "peelQual") (EVar "a")) (EApp (EVar "peelQual") (EVar "b"))) (arm (PTuple (PCon "TFun" PWild PWild (PVar "x")) (PCon "TFun" PWild PWild (PVar "y"))) () (EApp (EApp (EVar "returnedTypes") (EVar "x")) (EVar "y"))) (arm (PVar "types") () (EVar "types"))))
(DTypeSig false "isTuple" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTuple" ((PVar "t")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EBinOp "<<" (EVar "isSome") (EVar "tupleTagArity"))) (EApp (EVar "headTyconNameMono") (EVar "t"))))
(DTypeSig false "componentText" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "componentText" ((PVar "i") (PVar "expected")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this is component ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " of the tuple, where `"))) (EApp (EVar "$core.display") (EVar "expected"))) (ELit (LString "` is expected"))))
(DTypeSig false "generatedHead" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "generatedHead" ((PCon "None")) (EVar "False"))
(DFunDef false "generatedHead" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "name")) (arm (PCons (PLit (LString "")) (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "argumentText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "argumentText" ((PCon "Some" (PVar "name")) (PVar "slot") (PVar "arg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the argument is `")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` where `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "`"))))
(DFunDef false "argumentText" ((PCon "None") (PVar "slot") (PVar "arg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the argument is `")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` where `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "` is expected"))))
(DTypeSig false "argumentPartText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "argumentPartText" ((PCon "Some" (PVar "name")) (PVar "slot")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this is in an argument where `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "`"))))
(DFunDef false "argumentPartText" ((PCon "None") (PVar "slot")) (EBinOp "++" (EBinOp "++" (ELit (LString "this is in an argument where `")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "` is expected"))))
(DTypeSig false "importedCalleeHelp" (TyFun (TyCon "DynCtx") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importedCalleeHelp" ((PVar "dyn")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "dyn") "dcCallee")) (ELam ((PVar "name")) (ELet false (PVar "cells") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") (ELet false (PVar "decls") (EMatch (EFieldAccess (EFieldAccess (EVar "cells") "methodScopeCtxRef") "value") (arm (PCon "Some" (PTuple (PVar "ds") PWild PWild)) () (EVar "ds")) (arm (PCon "None") () (EListLit))) (ELet false (PVar "plain") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "currentImportOriginsRef") "value")) (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "importsByName") (EVar "name")) (EVar "decls"))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EApp (EVar "declTopFnNames") (EVar "decls"))))) (ELet false (PVar "owned") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "config") "value") "tcStdlibOwned") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "currentImportDefinersRef") "value")) (arm (PCon "Some" (PVar "mid")) ((GBool (EBinOp "&&" (EVar "plain") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "owned"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` here is `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` (selectively imported from `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`); an unqualified `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from any other module needs its own import"))))) (arm PWild () (EVar "None"))))))))))
(DTypeSig false "importsByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "importsByName" ((PVar "name") (PVar "decls")) (EApp (EApp (EVar "any") (EApp (EVar "importDeclNames") (EVar "name"))) (EVar "decls")))
(DTypeSig false "importDeclNames" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "importDeclNames" ((PVar "name") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importDeclNames") (EVar "name")) (EVar "d")))
(DFunDef false "importDeclNames" ((PVar "name") (PCon "DUse" PWild (PCon "UseGroup" PWild (PVar "ms")) PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "useMemberOrigin") (EVar "m")) (EVar "name")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (EVar "name"))))) (EVar "ms")))
(DFunDef false "importDeclNames" (PWild PWild) (EVar "False"))
(DTypeSig false "typeMismatchInDo" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "DoCtx") (TyCon "Unit"))))))
(DFunDef false "typeMismatchInDo" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "doCtx")) (EIf (EBinOp "/=" (EApp (EVar "monoIsApp") (EApp (EVar "normalize") (EVar "a"))) (EApp (EVar "monoIsApp") (EApp (EVar "normalize") (EVar "b")))) (EApp (EApp (EVar "recordDoMonadError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "doCtx")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "None")) (EVar "None")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "recordDoMonadError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DoCtx") (TyCon "Unit"))))
(DFunDef false "recordDoMonadError" ((PVar "mctx") (PVar "doCtx")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "doCtx") "doReported")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TDoNotMonad")) (ELit (LInt 1))) (EApp (EVar "Some") (EFieldAccess (EVar "doCtx") "doLoc"))) (EIf (EFieldAccess (EVar "doCtx") "doDeferred") (EVar "deferRequiresMonadMsg") (EVar "doRequiresMonadMsg"))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "builtinHeadIs" false) (mem "constrainedApplicationText" false) (mem "deferRequiresMonadMsg" false) (mem "doRequiresMonadMsg" false) (mem "unitTwinText" false) (mem "elselessIfHelp" false) (mem "appendsNumber" false) (mem "interpolateHelp" false) (mem "mismatchSides" false) (mem "sameSpellingHint" false) (mem "shapeMismatchHint" false) (mem "functionValueHint" false) (mem "typeMismatchMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ArgumentRead" true) (mem "DynCtx" true) (mem "DoCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "firstTupleCallHint" false) (mem "pushTypeError" false) (mem "pushTypeErrorOncePerExpr" false) (mem "recordOncePerBindingAs" false) (mem "recordTypeError" false) (mem "typeScopeHere" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "wAll" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "clashes" false) (mem "headTyconNameMono" false) (mem "monoIsApp" false) (mem "peelQual" false) (mem "sameRootId" false) (mem "spineArgs" false) (mem "spineHead" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "declTopFnNames" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "poisonMismatchVars" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false) (mem "ppMono" false) (mem "tupleTagArity" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "zip" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "UsePath" true) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ArgumentPlace" true) (mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "dedup" false) (mem "orElseOpt" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omLookup" false))))
(DTypeSig true "typeMismatch" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatch" ((PVar "dyn") (PVar "a") (PVar "b")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "typeMismatchReport") (EApp (EApp (EApp (EVar "blamedDyn") (EVar "dyn")) (EVar "a")) (EVar "b"))) (EVar "a")) (EVar "b")))))
(DTypeSig false "blamedDyn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "DynCtx")))))
(DFunDef false "blamedDyn" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcBlame") (arm (PCon "None") () (EVar "dyn")) (arm (PCon "Some" (PVar "place")) () (EApp (EApp (EVar "dynAtIfSome") (EApp (EApp (EVar "place") (EVar "a")) (EVar "b"))) (ERecordUpdate (EVar "dyn") ((fa "dcDo" (EVar "None"))))))))
(DTypeSig false "activeDo" (TyFun (TyCon "DynCtx") (TyApp (TyCon "Option") (TyCon "DoCtx"))))
(DFunDef false "activeDo" ((PVar "dyn")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "dyn") "dcDo")) (ELam ((PVar "doCtx")) (EIf (EFieldAccess (EFieldAccess (EVar "doCtx") "doReported") "value") (EVar "None") (EApp (EVar "Some") (EVar "doCtx"))))))
(DTypeSig false "mismatchHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "mismatchHere" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "typeMismatchMsg") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "a")) (EVar "b")))
(DTypeSig false "typeMismatchReport" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReport" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcMethodMismatch") (arm (PCon "Some" (PVar "mname")) () (EBlock (DoLet false false (PTuple (PVar "declared") (PVar "written")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "TMethodMismatch")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` has type "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString " but its interface declares "))) (EApp (EVar "$core.display") (EVar "declared"))) (ELit (LString ""))))))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "dyn") "dcForeignCall") (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "typeMismatchReportJoin") (EVar "dyn")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "typeMismatchReportJoin" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReportJoin" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcJoin") (arm (PCon "Some" (PCon "JoinElselessIf")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "elselessIfHelp"))) (EVar "None"))) (arm (PCon "Some" (PCon "JoinAppend")) ((GBool (EApp (EApp (EVar "appendsNumber") (EVar "a")) (EVar "b")))) (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "interpolateHelp"))) (EVar "None"))) (arm PWild () (EMatch (ETuple (EApp (EVar "activeDo") (EVar "dyn")) (EApp (EApp (EApp (EVar "constrainedApplicationHelp") (EVar "dyn")) (EVar "a")) (EVar "b"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "help"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "None"))) (arm PWild () (EApp (EApp (EApp (EVar "typeMismatchReportRest") (EVar "dyn")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "constrainedApplicationHelp" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constrainedApplicationHelp" ((PVar "dyn") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "dyn") "dcModule")) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "app") (PVar "plain") (PVar "ifaces"))) (EBlock (DoLet false false (PTuple (PVar "applied") (PVar "bare")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "app")) (EVar "plain"))) (DoLet false false (PVar "twin") (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Unit"))) (EVar "plain")) (EApp (EApp (EMethodRef "andThen") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "unitTwinText")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "constrainedApplicationText") (EVar "applied")) (EVar "bare")) (EVar "ifaces")))) (EVar "twin")))))) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EApp (EVar "appliedVarIfaces") (EVar "mctx")) (EVar "a")) (EVar "b"))) (EApp (EApp (EApp (EVar "appliedVarIfaces") (EVar "mctx")) (EVar "b")) (EVar "a")))))))
(DTypeSig false "appliedVarIfaces" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "Mono") (TyCon "Mono") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "appliedVarIfaces" ((PVar "mctx") (PVar "app") (PVar "plain")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "app")) (EApp (EVar "normalize") (EVar "plain"))) (arm (PTuple (PCon "TApp" PWild PWild) (PCon "TApp" PWild PWild)) () (EVar "None")) (arm (PTuple (PCon "TApp" PWild PWild) PWild) () (EMatch (EApp (EVar "normalize") (EApp (EVar "spineHead") (EVar "app"))) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EApp (EApp (EVar "ifacesConstrainingVar") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "cell"))) (arm (PList) () (EVar "None")) (arm (PVar "ifaces") () (EApp (EVar "Some") (ETuple (EVar "app") (EVar "plain") (EVar "ifaces")))))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ifacesConstrainingVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifacesConstrainingVar" ((PVar "mctx") (PVar "id")) (EBlock (DoLet false false (PVar "pending") (EBinOp "++" (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EApp (EVar "wAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")))) (DoLet false false (PVar "onVar") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (EApp (EVar "sameRootId") (EVar "id"))) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")))) (EVar "pending"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName"))) (EVar "onVar"))))))
(DTypeSig false "typeMismatchReportRest" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "typeMismatchReportRest" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EApp (EVar "activeDo") (EVar "dyn")) (arm (PCon "Some" (PVar "doCtx")) () (EApp (EApp (EApp (EApp (EVar "typeMismatchInDo") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "doCtx"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "firstTupleCallHint") (EFieldAccess (EVar "dyn") "dcModule")) (EListLit (EVar "a") (EVar "b"))) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatchOncePerExpr") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "sameSpellingHint") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentModuleRef") "value")) (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "None")) (EApp (EVar "Some") (EVar "help")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "help") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "shapeMismatchHint") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "orElseOpt") (EApp (EVar "importedCalleeHelp") (EVar "dyn"))) (EApp (EApp (EVar "functionValueHint") (EVar "a")) (EVar "b"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EVar "argumentNote") (EVar "dyn")) (EVar "a")) (EVar "b"))) (EVar "help")))))))))))
(DTypeSig false "pushMismatch" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "pushMismatch" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "note") (PVar "help")) (EBlock (DoLet false false (PVar "clause") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EVar "note"))) (DoExpr (EApp (EApp (EApp (EVar "recordOncePerBindingAs") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EVar "mismatchHere") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mismatchDiag") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "clause")) (EVar "help")) (EVar "None"))))))
(DTypeSig false "pushMismatchOncePerExpr" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Unit")))))))
(DFunDef false "pushMismatchOncePerExpr" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "help") (PVar "fix")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mismatchDiag") (EVar "dyn")) (EVar "a")) (EVar "b")) (ELit (LString ""))) (EVar "help")) (EVar "fix"))))
(DTypeSig false "mismatchDiag" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "TcDiag"))))))))
(DFunDef false "mismatchDiag" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "clause") (PVar "help") (PVar "fix")) (EBlock (DoLet false false (PVar "place") (EMatch (EFieldAccess (EVar "dyn") "dcArgument") (arm (PCon "Some" (PCon "WholeArgument" (PVar "call") (PVar "slot") (PVar "arg"))) ((GBool (EApp (EVar "not") (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee"))))) (EApp (EVar "Some") (ERecordCreate "ArgumentPlace" ((fa "apCall" (EApp (EVar "firstExprLoc") (EVar "call"))) (fa "apWanted" (EVar "slot")) (fa "apGiven" (EVar "arg")))))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "mismatchHere") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "a")) (EVar "b")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "clause"))) (ELit (LString "")))) (EVar "help")) (EVar "fix")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EApp (EVar "Mismatched") (EVar "a")) (EVar "b")) (EVar "place"))))))))
(DTypeSig false "argumentNote" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "argumentNote" ((PVar "dyn") (PVar "a") (PVar "b")) (EMatch (EFieldAccess (EVar "dyn") "dcArgument") (arm (PCon "Some" (PCon "WholeArgument" PWild (PVar "slot") (PVar "arg"))) () (EBlock (DoLet false false (PVar "whole") (ETuple (EApp (EVar "ppMono") (EVar "slot")) (EApp (EVar "ppMono") (EVar "arg")))) (DoLet false false (PVar "part") (ETuple (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee")) (EBinOp "==" (EVar "whole") (EVar "part"))) (EBinOp "==" (EVar "whole") (ETuple (EApp (EVar "snd") (EVar "part")) (EApp (EVar "fst") (EVar "part"))))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "takes") (PVar "given")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "slot")) (EVar "arg"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "argumentText") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "takes")) (EVar "given"))))))))) (arm (PCon "Some" (PCon "PartOfArgument" (PVar "slot"))) () (EBlock (DoLet false false (PVar "takes") (EApp (EVar "ppMono") (EVar "slot"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "generatedHead") (EFieldAccess (EVar "dyn") "dcCallee")) (EBinOp "==" (EVar "takes") (EApp (EVar "ppMono") (EVar "a")))) (EBinOp "==" (EVar "takes") (EApp (EVar "ppMono") (EVar "b")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "argumentPartText") (EFieldAccess (EVar "dyn") "dcCallee")) (EVar "takes"))))))) (arm (PCon "Some" (PCon "ReturnedValue" (PVar "declared") (PVar "given"))) () (EApp (EApp (EApp (EApp (EApp (EVar "returnedNote") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "declared")) (EVar "given"))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "returnedNote" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "returnedNote" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "expected") (PVar "given")) (EBlock (DoLet false false (PTuple (PVar "wanted") (PVar "tuple")) (EApp (EApp (EVar "returnedTypes") (EVar "expected")) (EVar "given"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isTuple") (EVar "wanted")) (EApp (EVar "isTuple") (EVar "tuple"))) (EBlock (DoLet false false (PVar "pair") (ETuple (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b")))) (DoLet false true (PVar "isPair") (ELam ((PTuple (PVar "x") (PVar "y"))) (EBlock (DoLet false false (PVar "there") (ETuple (EApp (EVar "ppMono") (EVar "x")) (EApp (EVar "ppMono") (EVar "y")))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "there") (EVar "pair")) (EBinOp "==" (EVar "there") (ETuple (EApp (EVar "snd") (EVar "pair")) (EApp (EVar "fst") (EVar "pair"))))))))) (DoLet false false (PVar "whole") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EVar "dyn") "dcModule"))) (EVar "wanted")) (EVar "tuple")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EApp (EVar "spineArgs") (EVar "wanted"))) (EApp (EVar "spineArgs") (EVar "tuple"))) (EVar "indexed")) (EApp (EDictApp "find") (ELam ((PTuple PWild (PTuple (PVar "x") (PVar "y")))) (EApp (EApp (EDictApp "any") (EVar "isPair")) (EApp (EApp (EVar "clashes") (EVar "x")) (EVar "y")))))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") PWild)) (EApp (EApp (EVar "componentText") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "whole"))))))) (EVar "None")))))
(DTypeSig false "returnedTypes" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "returnedTypes" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "peelQual") (EVar "a")) (EApp (EVar "peelQual") (EVar "b"))) (arm (PTuple (PCon "TFun" PWild PWild (PVar "x")) (PCon "TFun" PWild PWild (PVar "y"))) () (EApp (EApp (EVar "returnedTypes") (EVar "x")) (EVar "y"))) (arm (PVar "types") () (EVar "types"))))
(DTypeSig false "isTuple" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTuple" ((PVar "t")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EBinOp "<<" (EVar "isSome") (EVar "tupleTagArity"))) (EApp (EVar "headTyconNameMono") (EVar "t"))))
(DTypeSig false "componentText" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "componentText" ((PVar "i") (PVar "expected")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this is component ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " of the tuple, where `"))) (EApp (EVar "$core.display") (EVar "expected"))) (ELit (LString "` is expected"))))
(DTypeSig false "generatedHead" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "generatedHead" ((PCon "None")) (EVar "False"))
(DFunDef false "generatedHead" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "name")) (arm (PCons (PLit (LString "")) (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "argumentText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "argumentText" ((PCon "Some" (PVar "name")) (PVar "slot") (PVar "arg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the argument is `")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` where `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "`"))))
(DFunDef false "argumentText" ((PCon "None") (PVar "slot") (PVar "arg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the argument is `")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` where `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "` is expected"))))
(DTypeSig false "argumentPartText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "argumentPartText" ((PCon "Some" (PVar "name")) (PVar "slot")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this is in an argument where `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes `"))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "`"))))
(DFunDef false "argumentPartText" ((PCon "None") (PVar "slot")) (EBinOp "++" (EBinOp "++" (ELit (LString "this is in an argument where `")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString "` is expected"))))
(DTypeSig false "importedCalleeHelp" (TyFun (TyCon "DynCtx") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importedCalleeHelp" ((PVar "dyn")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "dyn") "dcCallee")) (ELam ((PVar "name")) (ELet false (PVar "cells") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") (ELet false (PVar "decls") (EMatch (EFieldAccess (EFieldAccess (EVar "cells") "methodScopeCtxRef") "value") (arm (PCon "Some" (PTuple (PVar "ds") PWild PWild)) () (EVar "ds")) (arm (PCon "None") () (EListLit))) (ELet false (PVar "plain") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "currentImportOriginsRef") "value")) (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "importsByName") (EVar "name")) (EVar "decls"))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EApp (EVar "declTopFnNames") (EVar "decls"))))) (ELet false (PVar "owned") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcGraph") "config") "value") "tcStdlibOwned") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "cells") "currentImportDefinersRef") "value")) (arm (PCon "Some" (PVar "mid")) ((GBool (EBinOp "&&" (EVar "plain") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "owned"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` here is `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` (selectively imported from `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`); an unqualified `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from any other module needs its own import"))))) (arm PWild () (EVar "None"))))))))))
(DTypeSig false "importsByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "importsByName" ((PVar "name") (PVar "decls")) (EApp (EApp (EDictApp "any") (EApp (EVar "importDeclNames") (EVar "name"))) (EVar "decls")))
(DTypeSig false "importDeclNames" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "importDeclNames" ((PVar "name") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importDeclNames") (EVar "name")) (EVar "d")))
(DFunDef false "importDeclNames" ((PVar "name") (PCon "DUse" PWild (PCon "UseGroup" PWild (PVar "ms")) PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "useMemberOrigin") (EVar "m")) (EVar "name")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (EVar "name"))))) (EVar "ms")))
(DFunDef false "importDeclNames" (PWild PWild) (EVar "False"))
(DTypeSig false "typeMismatchInDo" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "DoCtx") (TyCon "Unit"))))))
(DFunDef false "typeMismatchInDo" ((PVar "dyn") (PVar "a") (PVar "b") (PVar "doCtx")) (EIf (EBinOp "/=" (EApp (EVar "monoIsApp") (EApp (EVar "normalize") (EVar "a"))) (EApp (EVar "monoIsApp") (EApp (EVar "normalize") (EVar "b")))) (EApp (EApp (EVar "recordDoMonadError") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "doCtx")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "pushMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")) (EVar "None")) (EVar "None")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "recordDoMonadError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DoCtx") (TyCon "Unit"))))
(DFunDef false "recordDoMonadError" ((PVar "mctx") (PVar "doCtx")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "doCtx") "doReported")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TDoNotMonad")) (ELit (LInt 1))) (EApp (EVar "Some") (EFieldAccess (EVar "doCtx") "doLoc"))) (EIf (EFieldAccess (EVar "doCtx") "doDeferred") (EVar "deferRequiresMonadMsg") (EVar "doRequiresMonadMsg"))) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))))
