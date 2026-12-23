# META
source_lines=213
stages=DESUGAR,MARK
# SOURCE
-- The policy file `medaka run --policy <file>` reads: what the run may perform,
-- written by whoever starts the program and not by the program.
--
-- The file is TOML.  Its `[agent.capabilities]` table has one key per effect
-- label the run is granted:
--
--   [agent.capabilities]
--   Stdout = true                 # the label's whole domain
--   FileRead = "src/"             # one element of its domain
--   Exec = ["git", "gh"]          # any of these
--
--   [agent.capabilities.Net]      # a product label, one key per axis
--   Host = ["api.github.com"]
--   Method = ["GET"]
--
-- A label with no key is not granted.  Every other table of the file is left
-- alone, so the policy can live in a project's `medaka.toml`; a table under
-- `agent` other than `capabilities` is refused, because a policy that states
-- a rule this reader does not apply must not be read as a policy without it.
--
-- `[package.capabilities]` is what a program states it needs (`medaka manifest`
-- prints one) and grants nothing.  Its labels are kept so that a refusal of one
-- can say the file states the need and not the grant.
--
-- A grant is kept as written and becomes policy entries (`policyEntries`) once
-- the label's declared domain is known: an array is one set on a Set domain
-- and one entry per element on any other.

import toml.{Toml(..), TomlValue(..), keySegments, parseKeepingRepeats}
import string.{contains, split}
import list.{last, unique}
import frontend.ast.{EffParamTy(..), TyConOrigin(..)}
import types.capability_manifest.{FrozenAtom(..)}
import types.capability_policy.{ioNotGranted}
import types.effect_domain.{Param(..)}
import types.effect_param_decode.{dtopIn, writtenParam}
import types.effect_authority.{Authority(..), GrantShape(..), authGrantShape}
import types.effect_rows.{EffLabel(..), runtimeBoundLabels}
import support.util.{lookupAssoc}
import map as M

-- What a policy grants one label: its whole domain, some of its elements, or
-- some of the elements of each axis it names (`None` for an axis it grants
-- whole, as one it leaves out is).
public export data Grant =
  | Whole
  | Elements (List String)
  | Axes (List (String, Option (List String)))
  deriving (Eq, Debug)

public export data RunPolicy = RunPolicy {
  file : String,
  grants : List (String, Grant),
  declared : List String,
} deriving (Eq, Debug)

-- The policy the text of [file] states, or why it states none.
export
readPolicy : String -> String -> Result String RunPolicy
readPolicy file text = match parseKeepingRepeats text
  Err reason => Err "\{file}: \{reason}"
  Ok (Toml rows) => match grantsOf rows
    Err reason => Err "\{file}: \{reason}"
    Ok grants => Ok RunPolicy {
      file = file,
      grants = M.entries grants,
      declared = declaredLabels rows,
    }

-- The labels [rows] name under `[package.capabilities]`, in the file's order.
declaredLabels : List (String, TomlValue) -> List String
declaredLabels rows =
  unique
    (filterMap
      ((key, _) => match keySegments key
        "package" :: "capabilities" :: label :: _ => Some label
        _ => None)
      rows)

grantsOf : List (String, TomlValue) -> Result String (M.Map String Grant)
grantsOf rows0 = go rows0 empty
  where
    go [] grants = Ok grants
    go ((key, value) :: rest) grants = match keySegments key
      "agent" :: "capabilities" :: label :: _ if contains "." label =>
        Err (qualifiedLabel label)
      "agent" :: "capabilities" :: "IO" :: _ => Err ioNotGranted
      ["agent", "capabilities", label] => do
        grant <- labelGrant label value
        if M.has label grants then
          Err (twiceGranted label)
        else
          go rest (M.insert label grant grants)
      ["agent", "capabilities", label, axis] => do
        elements <- axisElements label axis value
        added <- withAxis label axis elements grants
        go rest added
      "agent" :: "capabilities" :: label :: _ =>
        Err
          "`[agent.capabilities.\{label}]` has a table inside it; an axis of `\{label}` is one key with a string or an array of strings"
      "agent" :: table :: _ =>
        Err
          "`[agent.\{table}]` is not a table `medaka run --policy` reads; it reads `[agent.capabilities]`"
      _ => go rest grants

-- A policy grants a label by its name alone (`policyEntries`), so a key that
-- puts a module in front of one grants nothing it could mean.
qualifiedLabel : String -> String
qualifiedLabel label =
  let bare = optionOr label (last (split "." label))
  "`\"\{label}\"` under `[agent.capabilities]` is no label a policy grants: a policy names a label alone, so write `\{bare}`, which grants the label `\{bare}` of every module"

twiceGranted : String -> String
twiceGranted label =
  "`\{label}` is granted both as a key and as a table under `[agent.capabilities]`; write one of them"

labelGrant : String -> TomlValue -> Result String Grant
labelGrant _ (TBool True) = Ok Whole
labelGrant _ (TString element) = Ok (Elements [element])
labelGrant _ (TArray elements) = Ok (Elements elements)
labelGrant label (TBool False) =
  Err
    "`\{label} = false` grants nothing; leave `\{label}` out of `[agent.capabilities]`"
labelGrant label (TInt _) =
  Err
    "`\{label}` is granted a number; write `true`, a string or an array of strings"

-- The elements of one axis; `None` for `axis = true`, the whole axis.
axisElements : String ->
  String ->
  TomlValue ->
  Result String (Option (List String))
axisElements _ _ (TBool True) = Ok None
axisElements _ _ (TString element) = Ok (Some [element])
axisElements _ _ (TArray elements) = Ok (Some elements)
axisElements label axis _ =
  Err
    "the axis `\{axis}` of `\{label}` is not `true`, a string or an array of strings"

withAxis : String ->
  String ->
  Option (List String) ->
  M.Map String Grant ->
  Result String (M.Map String Grant)
withAxis label axis elements grants = match M.get label grants
  None => Ok (M.insert label (Axes [(axis, elements)]) grants)
  Some (Axes axes) =>
    Ok (M.insert label (Axes (axes ++ [(axis, elements)])) grants)
  Some _ => Err (twiceGranted label)

-- The policy as the comparison reads one (`types.capability_policy`): each
-- grant written against the declared domain of its label.  [atoms] are the
-- demand's, which name the module a label of the program's own is declared
-- in; any other label is one of the language's.
export
policyEntries : List (String, Param) ->
  List FrozenAtom ->
  RunPolicy ->
  List (String, EffParamTy)
policyEntries domains atoms policy =
  let top label = match find (a => (a : FrozenAtom).label == label) atoms
    Some atom => atom.domainTop
    None => dtopIn domains (EffLabel label OriginBuiltin)
  flatMap
    ((label, grant) => map (p => (label, p)) (written (top label) grant))
    policy.grants

-- The file and program bounds [policy] grants, as (label, elements): what a run held to it
-- may reach, as real paths.  A label granted whole, or not at all, has none:
-- the first needs no bound and a program that performs the second does not
-- start.
export
policyFileBounds : List (String, Param) ->
  RunPolicy ->
  List (String, List String)
policyFileBounds domains policy =
  flatMap
    (label => match lookupAssoc label policy.grants
      Some (Elements elements) =>
        let top = dtopIn domains (EffLabel label OriginBuiltin)
        let granted =
          AJoin (map (e => AConst (writtenParam top (EPLit e))) elements)
        match authGrantShape granted
          GrantParts (parts@(_ :: _)) _ => [(label, parts)]
          GrantBottom => [(label, [""])]
          _ => []
      _ => [])
    runtimeBoundLabels

written : Param -> Grant -> List EffParamTy
written _ Whole = [EPTop]
written (PSet _) (Elements elements) = [EPSet elements]
written _ (Elements elements) = map EPLit elements
written (PProduct schema) (Axes axes) = map EPProduct (alternatives schema axes)
written _ (Axes axes) =
  [EPProduct (map ((axis, xs) => (axis, option EPTop EPSet xs)) axes)]

-- One product entry per choice of an element on each axis that is not a Set;
-- a Set axis takes its elements together, and an axis granted whole is left
-- out.  An axis the label does not have stays in, for the comparison to refuse.
alternatives : List (String, Param) ->
  List (String, Option (List String)) ->
  List (List (String, EffParamTy))
alternatives _ [] = [[]]
alternatives schema ((axis, elements) :: rest) =
  let later = alternatives schema rest
  let withEach choices =
    flatMap (choice => map ((axis, choice) :: _) later) choices
  match (elements, lookupAssoc axis schema)
    (None, Some _) => later
    (None, None) => withEach [EPTop]
    (Some xs, Some (PSet _)) => withEach [EPSet xs]
    (Some xs, _) => withEach (map EPLit xs)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "keySegments" false) (mem "parseKeepingRepeats" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "split" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "unique" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "FrozenAtom" true))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "ioNotGranted" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "dtopIn" false) (mem "writtenParam" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "GrantShape" true) (mem "authGrantShape" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "runtimeBoundLabels" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DUse false (UseAlias ("map") "M"))
(DData Public "Grant" () ((variant "Whole" (ConPos)) (variant "Elements" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "Axes" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DImpl true "Eq" ((TyCon "Grant")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Elements" (PVar "$der$a0")) (PCon "Elements" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Axes" (PVar "$der$a0")) (PCon "Axes" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Grant")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Whole") () (ELit (LString "Whole"))) (arm (PCon "Elements" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Elements ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Axes" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Axes ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "RunPolicy" () ((variant "RunPolicy" (ConNamed (field "file" (TyCon "String")) (field "grants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant")))) (field "declared" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "RunPolicy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "RunPolicy" ((rf "file" (PVar "$der$a0")) (rf "grants" (PVar "$der$a1")) (rf "declared" (PVar "$der$a2"))) false) (PRec "RunPolicy" ((rf "file" (PVar "$der$b0")) (rf "grants" (PVar "$der$b1")) (rf "declared" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "RunPolicy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "RunPolicy" ((rf "file" (PVar "$der$a0")) (rf "grants" (PVar "$der$a1")) (rf "declared" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RunPolicy {")) (ELit (LString " file = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", grants = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", declared = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "readPolicy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy")))))
(DFunDef false "readPolicy" ((PVar "file") (PVar "text")) (EMatch (EApp (EVar "parseKeepingRepeats") (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "Toml" (PVar "rows"))) () (EMatch (EApp (EVar "grantsOf") (EVar "rows")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "grants")) () (EApp (EVar "Ok") (ERecordCreate "RunPolicy" ((fa "file" (EVar "file")) (fa "grants" (EApp (EVar "M.entries") (EVar "grants"))) (fa "declared" (EApp (EVar "declaredLabels") (EVar "rows")))))))))))
(DTypeSig false "declaredLabels" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredLabels" ((PVar "rows")) (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EMatch (EApp (EVar "keySegments") (EVar "key")) (arm (PCons (PLit (LString "package")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") PWild))) () (EApp (EVar "Some") (EVar "label"))) (arm PWild () (EVar "None"))))) (EVar "rows"))))
(DTypeSig false "grantsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "grantsOf" ((PVar "rows0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "grants")) (EApp (EVar "Ok") (EVar "grants"))) (clause ((PCons (PTuple (PVar "key") (PVar "value")) (PVar "rest")) (PVar "grants")) (EMatch (EApp (EVar "keySegments") (EVar "key")) (arm (PCons (PLit (LString "agent")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") PWild))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "label")))) (EApp (EVar "Err") (EApp (EVar "qualifiedLabel") (EVar "label")))) (arm (PCons (PLit (LString "agent")) (PCons (PLit (LString "capabilities")) (PCons (PLit (LString "IO")) PWild))) () (EApp (EVar "Err") (EVar "ioNotGranted"))) (arm (PList (PLit (LString "agent")) (PLit (LString "capabilities")) (PVar "label")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "labelGrant") (EVar "label")) (EVar "value"))) (ELam ((PVar "grant")) (EIf (EApp (EApp (EVar "M.has") (EVar "label")) (EVar "grants")) (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EVar "grant")) (EVar "grants"))))))) (arm (PList (PLit (LString "agent")) (PLit (LString "capabilities")) (PVar "label") (PVar "axis")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "axisElements") (EVar "label")) (EVar "axis")) (EVar "value"))) (ELam ((PVar "elements")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "withAxis") (EVar "label")) (EVar "axis")) (EVar "elements")) (EVar "grants"))) (ELam ((PVar "added")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "added"))))))) (arm (PCons (PLit (LString "agent")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") PWild))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`[agent.capabilities.")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "]` has a table inside it; an axis of `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is one key with a string or an array of strings"))))) (arm (PCons (PLit (LString "agent")) (PCons (PVar "table") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`[agent.")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "]` is not a table `medaka run --policy` reads; it reads `[agent.capabilities]`"))))) (arm PWild () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "grants"))))))) (EApp (EApp (EVar "go") (EVar "rows0")) (EVar "empty"))))
(DTypeSig false "qualifiedLabel" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "qualifiedLabel" ((PVar "label")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "optionOr") (EVar "label")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "label"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`\"")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "\"` under `[agent.capabilities]` is no label a policy grants: a policy names a label alone, so write `"))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString "`, which grants the label `"))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString "` of every module"))))))
(DTypeSig false "twiceGranted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "twiceGranted" ((PVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is granted both as a key and as a table under `[agent.capabilities]`; write one of them"))))
(DTypeSig false "labelGrant" (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "labelGrant" (PWild (PCon "TBool" (PCon "True"))) (EApp (EVar "Ok") (EVar "Whole")))
(DFunDef false "labelGrant" (PWild (PCon "TString" (PVar "element"))) (EApp (EVar "Ok") (EApp (EVar "Elements") (EListLit (EVar "element")))))
(DFunDef false "labelGrant" (PWild (PCon "TArray" (PVar "elements"))) (EApp (EVar "Ok") (EApp (EVar "Elements") (EVar "elements"))))
(DFunDef false "labelGrant" ((PVar "label") (PCon "TBool" (PCon "False"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = false` grants nothing; leave `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` out of `[agent.capabilities]`")))))
(DFunDef false "labelGrant" ((PVar "label") (PCon "TInt" PWild)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is granted a number; write `true`, a string or an array of strings")))))
(DTypeSig false "axisElements" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "axisElements" (PWild PWild (PCon "TBool" (PCon "True"))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "axisElements" (PWild PWild (PCon "TString" (PVar "element"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (EVar "element")))))
(DFunDef false "axisElements" (PWild PWild (PCon "TArray" (PVar "elements"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "elements"))))
(DFunDef false "axisElements" ((PVar "label") (PVar "axis") PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the axis `")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is not `true`, a string or an array of strings")))))
(DTypeSig false "withAxis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant"))))))))
(DFunDef false "withAxis" ((PVar "label") (PVar "axis") (PVar "elements") (PVar "grants")) (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EVar "grants")) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Axes") (EListLit (ETuple (EVar "axis") (EVar "elements"))))) (EVar "grants")))) (arm (PCon "Some" (PCon "Axes" (PVar "axes"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Axes") (EBinOp "++" (EVar "axes") (EListLit (ETuple (EVar "axis") (EVar "elements")))))) (EVar "grants")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label"))))))
(DTypeSig true "policyEntries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))))
(DFunDef false "policyEntries" ((PVar "domains") (PVar "atoms") (PVar "policy")) (EBlock (DoLet false true (PVar "top") (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "a")) (EBinOp "==" (EFieldAccess (EAnnot (EVar "a") (TyCon "FrozenAtom")) "label") (EVar "label")))) (EVar "atoms")) (arm (PCon "Some" (PVar "atom")) () (EFieldAccess (EVar "atom") "domainTop")) (arm (PCon "None") () (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EVar "label")) (EVar "OriginBuiltin"))))))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "label") (PVar "grant"))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "label") (EVar "p")))) (EApp (EApp (EVar "written") (EApp (EVar "top") (EVar "label"))) (EVar "grant"))))) (EFieldAccess (EVar "policy") "grants")))))
(DTypeSig true "policyFileBounds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "policyFileBounds" ((PVar "domains") (PVar "policy")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EVar "label")) (EVar "OriginBuiltin")))) (DoLet false false (PVar "granted") (EApp (EVar "AJoin") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "AConst") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EApp (EVar "EPLit") (EVar "e")))))) (EVar "elements")))) (DoExpr (EMatch (EApp (EVar "authGrantShape") (EVar "granted")) (arm (PCon "GrantParts" (PAs "parts" (PCons PWild PWild)) PWild) () (EListLit (ETuple (EVar "label") (EVar "parts")))) (arm (PCon "GrantBottom") () (EListLit (ETuple (EVar "label") (EListLit (ELit (LString "")))))) (arm PWild () (EListLit)))))) (arm PWild () (EListLit))))) (EVar "runtimeBoundLabels")))
(DTypeSig false "written" (TyFun (TyCon "Param") (TyFun (TyCon "Grant") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "written" (PWild (PCon "Whole")) (EListLit (EVar "EPTop")))
(DFunDef false "written" ((PCon "PSet" PWild) (PCon "Elements" (PVar "elements"))) (EListLit (EApp (EVar "EPSet") (EVar "elements"))))
(DFunDef false "written" (PWild (PCon "Elements" (PVar "elements"))) (EApp (EApp (EVar "map") (EVar "EPLit")) (EVar "elements")))
(DFunDef false "written" ((PCon "PProduct" (PVar "schema")) (PCon "Axes" (PVar "axes"))) (EApp (EApp (EVar "map") (EVar "EPProduct")) (EApp (EApp (EVar "alternatives") (EVar "schema")) (EVar "axes"))))
(DFunDef false "written" (PWild (PCon "Axes" (PVar "axes"))) (EListLit (EApp (EVar "EPProduct") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "axis") (PVar "xs"))) (ETuple (EVar "axis") (EApp (EApp (EApp (EVar "option") (EVar "EPTop")) (EVar "EPSet")) (EVar "xs"))))) (EVar "axes")))))
(DTypeSig false "alternatives" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))))
(DFunDef false "alternatives" (PWild (PList)) (EListLit (EListLit)))
(DFunDef false "alternatives" ((PVar "schema") (PCons (PTuple (PVar "axis") (PVar "elements")) (PVar "rest"))) (EBlock (DoLet false false (PVar "later") (EApp (EApp (EVar "alternatives") (EVar "schema")) (EVar "rest"))) (DoLet false true (PVar "withEach") (ELam ((PVar "choices")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "choice")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "axis") (EVar "choice")) (EVar "$sec$s")))) (EVar "later")))) (EVar "choices")))) (DoExpr (EMatch (ETuple (EVar "elements") (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "schema"))) (arm (PTuple (PCon "None") (PCon "Some" PWild)) () (EVar "later")) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "withEach") (EListLit (EVar "EPTop")))) (arm (PTuple (PCon "Some" (PVar "xs")) (PCon "Some" (PCon "PSet" PWild))) () (EApp (EVar "withEach") (EListLit (EApp (EVar "EPSet") (EVar "xs"))))) (arm (PTuple (PCon "Some" (PVar "xs")) PWild) () (EApp (EVar "withEach") (EApp (EApp (EVar "map") (EVar "EPLit")) (EVar "xs"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "keySegments" false) (mem "parseKeepingRepeats" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "split" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "unique" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "FrozenAtom" true))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "ioNotGranted" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "dtopIn" false) (mem "writtenParam" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "GrantShape" true) (mem "authGrantShape" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "runtimeBoundLabels" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DUse false (UseAlias ("map") "M"))
(DData Public "Grant" () ((variant "Whole" (ConPos)) (variant "Elements" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "Axes" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DImpl true "Eq" ((TyCon "Grant")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Elements" (PVar "$der$a0")) (PCon "Elements" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Axes" (PVar "$der$a0")) (PCon "Axes" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Grant")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Whole") () (ELit (LString "Whole"))) (arm (PCon "Elements" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Elements ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Axes" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Axes ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "RunPolicy" () ((variant "RunPolicy" (ConNamed (field "file" (TyCon "String")) (field "grants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant")))) (field "declared" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "RunPolicy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "RunPolicy" ((rf "file" (PVar "$der$a0")) (rf "grants" (PVar "$der$a1")) (rf "declared" (PVar "$der$a2"))) false) (PRec "RunPolicy" ((rf "file" (PVar "$der$b0")) (rf "grants" (PVar "$der$b1")) (rf "declared" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "RunPolicy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "RunPolicy" ((rf "file" (PVar "$der$a0")) (rf "grants" (PVar "$der$a1")) (rf "declared" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RunPolicy {")) (ELit (LString " file = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", grants = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", declared = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "readPolicy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy")))))
(DFunDef false "readPolicy" ((PVar "file") (PVar "text")) (EMatch (EApp (EVar "parseKeepingRepeats") (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "Toml" (PVar "rows"))) () (EMatch (EApp (EVar "grantsOf") (EVar "rows")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "grants")) () (EApp (EVar "Ok") (ERecordCreate "RunPolicy" ((fa "file" (EVar "file")) (fa "grants" (EApp (EVar "M.entries") (EVar "grants"))) (fa "declared" (EApp (EVar "declaredLabels") (EVar "rows")))))))))))
(DTypeSig false "declaredLabels" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredLabels" ((PVar "rows")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EMatch (EApp (EVar "keySegments") (EVar "key")) (arm (PCons (PLit (LString "package")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") PWild))) () (EApp (EVar "Some") (EVar "label"))) (arm PWild () (EVar "None"))))) (EVar "rows"))))
(DTypeSig false "grantsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "grantsOf" ((PVar "rows0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "grants")) (EApp (EVar "Ok") (EVar "grants"))) (clause ((PCons (PTuple (PVar "key") (PVar "value")) (PVar "rest")) (PVar "grants")) (EMatch (EApp (EVar "keySegments") (EVar "key")) (arm (PCons (PLit (LString "agent")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") PWild))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "label")))) (EApp (EVar "Err") (EApp (EVar "qualifiedLabel") (EVar "label")))) (arm (PCons (PLit (LString "agent")) (PCons (PLit (LString "capabilities")) (PCons (PLit (LString "IO")) PWild))) () (EApp (EVar "Err") (EVar "ioNotGranted"))) (arm (PList (PLit (LString "agent")) (PLit (LString "capabilities")) (PVar "label")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "labelGrant") (EVar "label")) (EVar "value"))) (ELam ((PVar "grant")) (EIf (EApp (EApp (EVar "M.has") (EVar "label")) (EVar "grants")) (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EVar "grant")) (EVar "grants"))))))) (arm (PList (PLit (LString "agent")) (PLit (LString "capabilities")) (PVar "label") (PVar "axis")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "axisElements") (EVar "label")) (EVar "axis")) (EVar "value"))) (ELam ((PVar "elements")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "withAxis") (EVar "label")) (EVar "axis")) (EVar "elements")) (EVar "grants"))) (ELam ((PVar "added")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "added"))))))) (arm (PCons (PLit (LString "agent")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") PWild))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`[agent.capabilities.")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "]` has a table inside it; an axis of `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is one key with a string or an array of strings"))))) (arm (PCons (PLit (LString "agent")) (PCons (PVar "table") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`[agent.")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "]` is not a table `medaka run --policy` reads; it reads `[agent.capabilities]`"))))) (arm PWild () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "grants"))))))) (EApp (EApp (EVar "go") (EVar "rows0")) (EMethodRef "empty"))))
(DTypeSig false "qualifiedLabel" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "qualifiedLabel" ((PVar "label")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "optionOr") (EVar "label")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "label"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`\"")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "\"` under `[agent.capabilities]` is no label a policy grants: a policy names a label alone, so write `"))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString "`, which grants the label `"))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString "` of every module"))))))
(DTypeSig false "twiceGranted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "twiceGranted" ((PVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is granted both as a key and as a table under `[agent.capabilities]`; write one of them"))))
(DTypeSig false "labelGrant" (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "labelGrant" (PWild (PCon "TBool" (PCon "True"))) (EApp (EVar "Ok") (EVar "Whole")))
(DFunDef false "labelGrant" (PWild (PCon "TString" (PVar "element"))) (EApp (EVar "Ok") (EApp (EVar "Elements") (EListLit (EVar "element")))))
(DFunDef false "labelGrant" (PWild (PCon "TArray" (PVar "elements"))) (EApp (EVar "Ok") (EApp (EVar "Elements") (EVar "elements"))))
(DFunDef false "labelGrant" ((PVar "label") (PCon "TBool" (PCon "False"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = false` grants nothing; leave `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` out of `[agent.capabilities]`")))))
(DFunDef false "labelGrant" ((PVar "label") (PCon "TInt" PWild)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is granted a number; write `true`, a string or an array of strings")))))
(DTypeSig false "axisElements" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "axisElements" (PWild PWild (PCon "TBool" (PCon "True"))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "axisElements" (PWild PWild (PCon "TString" (PVar "element"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (EVar "element")))))
(DFunDef false "axisElements" (PWild PWild (PCon "TArray" (PVar "elements"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "elements"))))
(DFunDef false "axisElements" ((PVar "label") (PVar "axis") PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the axis `")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is not `true`, a string or an array of strings")))))
(DTypeSig false "withAxis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant"))))))))
(DFunDef false "withAxis" ((PVar "label") (PVar "axis") (PVar "elements") (PVar "grants")) (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EVar "grants")) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Axes") (EListLit (ETuple (EVar "axis") (EVar "elements"))))) (EVar "grants")))) (arm (PCon "Some" (PCon "Axes" (PVar "axes"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Axes") (EBinOp "++" (EVar "axes") (EListLit (ETuple (EVar "axis") (EVar "elements")))))) (EVar "grants")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label"))))))
(DTypeSig true "policyEntries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "FrozenAtom")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))))
(DFunDef false "policyEntries" ((PVar "domains") (PVar "atoms") (PVar "policy")) (EBlock (DoLet false true (PVar "top") (ELam ((PVar "label")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "a")) (EBinOp "==" (EFieldAccess (EAnnot (EVar "a") (TyCon "FrozenAtom")) "label") (EVar "label")))) (EVar "atoms")) (arm (PCon "Some" (PVar "atom")) () (EFieldAccess (EVar "atom") "domainTop")) (arm (PCon "None") () (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EVar "label")) (EVar "OriginBuiltin"))))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "label") (PVar "grant"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "label") (EVar "p")))) (EApp (EApp (EVar "written") (EApp (EVar "top") (EVar "label"))) (EVar "grant"))))) (EFieldAccess (EVar "policy") "grants")))))
(DTypeSig true "policyFileBounds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "policyFileBounds" ((PVar "domains") (PVar "policy")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EVar "label")) (EVar "OriginBuiltin")))) (DoLet false false (PVar "granted") (EApp (EVar "AJoin") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EVar "AConst") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EApp (EVar "EPLit") (EVar "e")))))) (EVar "elements")))) (DoExpr (EMatch (EApp (EVar "authGrantShape") (EVar "granted")) (arm (PCon "GrantParts" (PAs "parts" (PCons PWild PWild)) PWild) () (EListLit (ETuple (EVar "label") (EVar "parts")))) (arm (PCon "GrantBottom") () (EListLit (ETuple (EVar "label") (EListLit (ELit (LString "")))))) (arm PWild () (EListLit)))))) (arm PWild () (EListLit))))) (EVar "runtimeBoundLabels")))
(DTypeSig false "written" (TyFun (TyCon "Param") (TyFun (TyCon "Grant") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "written" (PWild (PCon "Whole")) (EListLit (EVar "EPTop")))
(DFunDef false "written" ((PCon "PSet" PWild) (PCon "Elements" (PVar "elements"))) (EListLit (EApp (EVar "EPSet") (EVar "elements"))))
(DFunDef false "written" (PWild (PCon "Elements" (PVar "elements"))) (EApp (EApp (EMethodRef "map") (EVar "EPLit")) (EVar "elements")))
(DFunDef false "written" ((PCon "PProduct" (PVar "schema")) (PCon "Axes" (PVar "axes"))) (EApp (EApp (EMethodRef "map") (EVar "EPProduct")) (EApp (EApp (EVar "alternatives") (EVar "schema")) (EVar "axes"))))
(DFunDef false "written" (PWild (PCon "Axes" (PVar "axes"))) (EListLit (EApp (EVar "EPProduct") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "axis") (PVar "xs"))) (ETuple (EVar "axis") (EApp (EApp (EApp (EVar "option") (EVar "EPTop")) (EVar "EPSet")) (EVar "xs"))))) (EVar "axes")))))
(DTypeSig false "alternatives" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))))
(DFunDef false "alternatives" (PWild (PList)) (EListLit (EListLit)))
(DFunDef false "alternatives" ((PVar "schema") (PCons (PTuple (PVar "axis") (PVar "elements")) (PVar "rest"))) (EBlock (DoLet false false (PVar "later") (EApp (EApp (EVar "alternatives") (EVar "schema")) (EVar "rest"))) (DoLet false true (PVar "withEach") (ELam ((PVar "choices")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "choice")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "axis") (EVar "choice")) (EVar "$sec$s")))) (EVar "later")))) (EVar "choices")))) (DoExpr (EMatch (ETuple (EVar "elements") (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "schema"))) (arm (PTuple (PCon "None") (PCon "Some" PWild)) () (EVar "later")) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "withEach") (EListLit (EVar "EPTop")))) (arm (PTuple (PCon "Some" (PVar "xs")) (PCon "Some" (PCon "PSet" PWild))) () (EApp (EVar "withEach") (EListLit (EApp (EVar "EPSet") (EVar "xs"))))) (arm (PTuple (PCon "Some" (PVar "xs")) PWild) () (EApp (EVar "withEach") (EApp (EApp (EMethodRef "map") (EVar "EPLit")) (EVar "xs"))))))))
