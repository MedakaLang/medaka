# META
source_lines=333
stages=DESUGAR,MARK
# SOURCE
-- tc_effect_origin: what an effect report says of where its label comes from.
--
-- A report that a row holds a label its place does not allow stands at an argument or at a
-- call, and the label is in the type of a function: of one the place names, or of one it is
-- an argument of.  The function is looked for in the tree once a module's check is done,
-- by the type each name has, and the report's help names it.  Of a function of the module
-- with no signature, which takes its labels from its body, the help also names the one
-- there that has the label.

import types.tc_diag_text.{locWithin}
import types.tc_expr_shape.{endsIn, occurrenceName}
import types.publish.{TcDiag(..)}
import types.tc_mono.{locEq}
import types.repr.{Mono(..), Scheme(..), normalize}
import types.effect_rows.{EffRow, atomLabel, effrowLabels, renderAtoms}
import frontend.ast.{Decl(..), Expr(..), Loc(..), NameRef(..), stripLocE}
import frontend.ast_walk.{BodyOwner(..), DeclBody(..), childExprs, declBodies}
import frontend.desugar.{exprSpanLoc}
import support.diag_codes.{DiagCode(..)}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}
import support.util.{contains, isNonEmptyL, joinWith}
import list.{findMap, head, partition, unique}
import string.{endsWith, split, stripPrefix, toChars}
import string as S

-- The errors [diags] of the module [decls], each effect report saying where its label comes
-- from.  [typeOf] is the type a name of the module's scope has.
export
effectOriginHelps : (String -> Option Scheme) ->
  List Decl ->
  List TcDiag ->
  List TcDiag
effectOriginHelps typeOf decls diags =
  if any (d => isNonEmptyL (labelsReported d)) diags then
    let scope = Scope {
      scBodies = flatMap declBodies decls,
      scSigned = omFromNames (flatMap signedNames decls) omEmpty,
      scTypeOf = typeOf,
    }
    map (originHelp scope) diags
  else
    diags

data Scope = Scope {
  scBodies : List DeclBody,
  scSigned : OrdMap Unit,
  scTypeOf : String -> Option Scheme,
}

-- Only a signature declares a name's type, so the wildcard is right for every other Decl.
signedNames : Decl -> List String
signedNames (DAttrib _ d) = signedNames d
signedNames (DTypeSig _ name _ _) = [name]
signedNames _ = []

-- ── the labels a report is about ─────────────────────────────────────────────

-- The labels the error [d] says are where they are not allowed, or on one side of two
-- types that must agree.  A label the place allows under a bound is not one: what is wrong
-- there is a value, not where the label comes from.  The wordings are `effectLeakMsg`'s and
-- `indexRowMismatchMsg`'s: a message worded otherwise is about no label here, so a change
-- of either wording ends this help and nothing else.
labelsReported : TcDiag -> List String
labelsReported (TcDiag TEffectLeak _ _ msg _ _ _) =
  match split "> where only <" msg
    [before, after] =>
      let performed = option [] labelsIn (stripPrefix "performs <" before)
      labelsBeyond performed (rowText after)
    _ => []
labelsReported (TcDiag TEffectIndexMismatch _ _ msg _ _ _) =
  match map (split "> vs <") (stripPrefix "effect index mismatch: <" msg)
    Some [one, rest] =>
      let other = rowText rest
      labelsBeyond (labelsIn one) other ++ labelsBeyond (labelsIn other) one
    _ => []
labelsReported _ = []

-- Those of [labels] that the printed row [row] does not hold.
labelsBeyond : List String -> String -> List String
labelsBeyond labels row =
  let held = labelsIn row
  filter (l => not (contains l held)) labels

-- The row that [text] starts inside.
rowText : String -> String
rowText text = optionOr "" (head (split ">" text))

-- The labels of a row as a message prints it: what stands before a bound or the row's tail.
-- A bound that holds a comma is cut there, and its pieces are no label.
labelsIn : String -> List String
labelsIn row =
  let atoms = optionOr "" (head (split " | " row))
  unique
    (filter
      (isLabel << toList << toChars)
      (filterMap (head << split " ") (split ", " atoms)))

isLabel : List Char -> Bool
isLabel (c :: _) = c >= 'A' && c <= 'Z'
isLabel [] = False

-- ── where a label comes from ─────────────────────────────────────────────────

-- The function a label comes from: its name, where that is written, and the call it is the
-- head of where the report stands at an argument of that call.
data Origin = Origin {
  orName : String,
  orAt : Option Loc,
  orCall : Option Expr,
}

originHelp : Scope -> TcDiag -> TcDiag
originHelp scope (d@(TcDiag code sev (Some loc) msg help fix behind)) =
  let labels = labelsReported d
  let alone = isNone help && endsWith "> is allowed" msg
  match filterMap (sourceOf scope loc alone) labels
    [] => d
    found =>
      let note = joinWith "; " (map (sentence (length labels)) (bySource found))
      let both = option note (h => "\{h}; \{note}") help
      TcDiag code sev (Some loc) msg (Some both) fix behind
originHelp _ d = d

-- Where the labels [soLabels] come from, as it is printed, and what refuses them there,
-- where the report's own text does not say.
data Source = Source {
  soLabels : List String,
  soFrom : String,
  soRefusedBy : Option String,
}

-- The source of [label], reported at [loc].  [alone] says the report names nothing that
-- refuses it.
sourceOf : Scope -> Loc -> Bool -> String -> Option Source
sourceOf scope loc alone label =
  findMap
    ((DeclBody owner body) => match pathTo loc body
      [] => None
      at :: calls => do
        origin <- originOn scope label at calls
        if namesItself scope loc origin then
          None
        else
          Some Source {
            soLabels = [label],
            soFrom = originName scope label origin,
            soRefusedBy = refusedBy scope alone owner body at calls origin,
          })
    scope.scBodies

-- One source for the labels of [found] that come from one place and are refused by one.
bySource : List Source -> List Source
bySource [] = []
bySource (s :: rest) =
  let (same, others) =
    partition (o => o.soFrom == s.soFrom && o.soRefusedBy == s.soRefusedBy) rest
  { s | soLabels = s.soLabels ++ flatMap (o => o.soLabels) same }
    :: bySource others

-- [total] is how many labels the report is about: many of them that share a source are not
-- listed a second time.
sentence : Int -> Source -> String
sentence total source =
  let (what, comes, them) = match source.soLabels
    [label] => ("`\{label}`", "comes", "it")
    labels if length labels == total && total > 3 => (
      "these effects",
      "come",
      "them",
    )
    labels => (joinWith ", " (map (l => "`\{l}`") labels), "come", "them")
  "\{what} \{comes} from \{source.soFrom}\{option "" (by => ", and \{by} does not allow \{them} there") source.soRefusedBy}"

-- The caret is on the name of a function another module or a signature gives its type: it
-- says where the label comes from already.
namesItself : Scope -> Loc -> Origin -> Bool
namesItself scope (Loc _ line col _ _) origin = match origin.orAt
  Some (Loc _ l c _ _) =>
    l == line && c == col && isNone (bodyOf scope origin.orName)
  None => False

-- The body of the function [name] of this module, which has no signature.
bodyOf : Scope -> String -> Option Expr
bodyOf scope name =
  if omHasKey name scope.scSigned then
    None
  else
    findMap
      ((DeclBody owner body) => match owner
        OwnerClause n _ if n == name => Some body
        OwnerLetGroup n _ if n == name => Some body
        _ => None)
      scope.scBodies

originName : Scope -> String -> Origin -> String
originName scope label origin =
  let through = do
    body <- bodyOf scope origin.orName
    (inner, _) <- occurrenceWith scope label [origin.orName] body
    Some inner
  "`\{origin.orName}`\{option "" (n => ", through `\{n}`") through}"

-- Which type refuses the label: that of the function [at] is handed to, or the signature of
-- the binding whose value the call is.
refusedBy : Scope ->
  Bool ->
  BodyOwner ->
  Expr ->
  Expr ->
  List Expr ->
  Origin ->
  Option String
refusedBy scope alone owner body at calls origin = match (
  origin.orCall,
  calls,
  owner,
)
  (None, call :: _, _) if isSome (occurrenceName (stripLocE at)) =>
    map (f => "the type of `\{f}`") (headName call)
  (Some call, _, OwnerClause name _) if alone
    && omHasKey name scope.scSigned
    && isValueOf call body => Some "the signature of `\{name}`"
  _ => None

-- Whether [call] is an expression whose value [body] returns.
isValueOf : Expr -> Expr -> Bool
isValueOf call body = match exprSpanLoc call
  Some at => endsIn (option False (locEq at) << exprSpanLoc) body
  None => False

-- The function [label] comes from, for a report at [at]: one named there, or else the head
-- of the nearest of the calls [calls] that [at] is in an argument of.
originOn : Scope -> String -> Expr -> List Expr -> Option Origin
originOn scope label at calls =
  let here =
    map
      ((name, loc) => Origin { orName = name, orAt = loc, orCall = None })
      (occurrenceWith scope label [] at)
  let around _ =
    findMap
      (call => do
        name <- headName call
        if hasLabel scope label name then
          Some Origin {
            orName = name,
            orAt = headLoc call,
            orCall = Some call,
          }
        else
          None)
      calls
  match here
    None => around ()
    found => found

-- The first name in [e], outside [skipped], whose type has [label], with its place.
occurrenceWith : Scope ->
  String ->
  List String ->
  Expr ->
  Option (String, Option Loc)
occurrenceWith scope label skipped e0 = go None e0
  where
    go _ (ELoc loc e) = go (Some loc) e
    go at e = match globalName e
      Some name =>
        if not (contains name skipped) && hasLabel scope label name then
          Some (name, at)
        else
          None
      None => findMap (go None) (childExprs e)

-- The name of a function of the module's scope, as the source writes it.  A local binder's
-- type is not at hand, and a `$` is in the names a pass makes.
globalName : Expr -> Option String
globalName (ERef _ (Local _)) = None
globalName (EDictAt _ (Local _) _) = None
globalName e = match occurrenceName e
  Some name if not (S.contains "$" name) => Some name
  _ => None

-- Whether a call of the function [name] can bring [label]: it is in a row of the function's
-- own arrows or in the type of what it returns, and not only in what it takes.
hasLabel : Scope -> String -> String -> Bool
hasLabel scope label name = match scope.scTypeOf name
  Some (Forall _ _ _ _ _ t) => any (rowHas label) (rowsGiven t)
  None => False

rowHas : String -> EffRow -> Bool
rowHas label row =
  let atoms = effrowLabels row
  any (a => atomLabel a == label) atoms
    || contains label (labelsIn (renderAtoms atoms))

rowsGiven : Mono -> List EffRow
rowsGiven t = match normalize t
  TFun _ row result => row :: rowsGiven result
  TApp f x => rowsGiven f ++ rowsGiven x
  TQual inner _ => rowsGiven inner
  TEff row => [row]
  TVar _ | TCon _ _ | TRigid _ | TAuth _ => []

-- ── the place of a report ────────────────────────────────────────────────────

-- The expression whose span is [loc], with the calls it is in an argument of, the nearest
-- first; nothing where no expression of [body] has that span.
pathTo : Loc -> Expr -> List Expr
pathTo loc body = go [] body
  where
    go calls e = match exprSpanLoc e
      Some span if locEq span loc => e :: calls
      Some span if locWithin span loc => inside calls (stripLocE e)
      _ => []
    inside calls (e@(EApp _ _)) =
      let (hd, args) = spine e []
      match go calls hd
        [] => firstPath (map (go (e :: calls)) args)
        found => found
    inside calls e = firstPath (map (go calls) (childExprs e))

spine : Expr -> List Expr -> (Expr, List Expr)
spine e args = match stripLocE e
  EApp f x => spine f (x :: args)
  _ => (e, args)

firstPath : List (List a) -> List a
firstPath paths = optionOr [] (find isNonEmptyL paths)

headName : Expr -> Option String
headName call = globalName (stripLocE (fst (spine call [])))

headLoc : Expr -> Option Loc
headLoc call = exprSpanLoc (fst (spine call []))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "locWithin" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "endsIn" false) (mem "occurrenceName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "locEq" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false) (mem "atomLabel" false) (mem "effrowLabels" false) (mem "renderAtoms" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Loc" true) (mem "NameRef" true) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "isNonEmptyL" false) (mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "partition" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "split" false) (mem "stripPrefix" false) (mem "toChars" false))))
(DUse false (UseAlias ("string") "S"))
(DTypeSig true "effectOriginHelps" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "effectOriginHelps" ((PVar "typeOf") (PVar "decls") (PVar "diags")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EApp (EVar "isNonEmptyL") (EApp (EVar "labelsReported") (EVar "d"))))) (EVar "diags")) (EBlock (DoLet false false (PVar "scope") (ERecordCreate "Scope" ((fa "scBodies" (EApp (EApp (EVar "flatMap") (EVar "declBodies")) (EVar "decls"))) (fa "scSigned" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "signedNames")) (EVar "decls"))) (EVar "omEmpty"))) (fa "scTypeOf" (EVar "typeOf"))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "originHelp") (EVar "scope"))) (EVar "diags")))) (EVar "diags")))
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scBodies" (TyApp (TyCon "List") (TyCon "DeclBody"))) (field "scSigned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scTypeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))) ())
(DTypeSig false "signedNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "signedNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "signedNames") (EVar "d")))
(DFunDef false "signedNames" ((PCon "DTypeSig" PWild (PVar "name") PWild PWild)) (EListLit (EVar "name")))
(DFunDef false "signedNames" (PWild) (EListLit))
(DTypeSig false "labelsReported" (TyFun (TyCon "TcDiag") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "labelsReported" ((PCon "TcDiag" (PCon "TEffectLeak") PWild PWild (PVar "msg") PWild PWild PWild)) (EMatch (EApp (EApp (EVar "split") (ELit (LString "> where only <"))) (EVar "msg")) (arm (PList (PVar "before") (PVar "after")) () (EBlock (DoLet false false (PVar "performed") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "labelsIn")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "performs <"))) (EVar "before")))) (DoExpr (EApp (EApp (EVar "labelsBeyond") (EVar "performed")) (EApp (EVar "rowText") (EVar "after")))))) (arm PWild () (EListLit))))
(DFunDef false "labelsReported" ((PCon "TcDiag" (PCon "TEffectIndexMismatch") PWild PWild (PVar "msg") PWild PWild PWild)) (EMatch (EApp (EApp (EVar "map") (EApp (EVar "split") (ELit (LString "> vs <")))) (EApp (EApp (EVar "stripPrefix") (ELit (LString "effect index mismatch: <"))) (EVar "msg"))) (arm (PCon "Some" (PList (PVar "one") (PVar "rest"))) () (EBlock (DoLet false false (PVar "other") (EApp (EVar "rowText") (EVar "rest"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "labelsBeyond") (EApp (EVar "labelsIn") (EVar "one"))) (EVar "other")) (EApp (EApp (EVar "labelsBeyond") (EApp (EVar "labelsIn") (EVar "other"))) (EVar "one")))))) (arm PWild () (EListLit))))
(DFunDef false "labelsReported" (PWild) (EListLit))
(DTypeSig false "labelsBeyond" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "labelsBeyond" ((PVar "labels") (PVar "row")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "labelsIn") (EVar "row"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "l")) (EVar "held"))))) (EVar "labels")))))
(DTypeSig false "rowText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowText" ((PVar "text")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString ">"))) (EVar "text")))))
(DTypeSig false "labelsIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "labelsIn" ((PVar "row")) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString " | "))) (EVar "row"))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "filter") (EBinOp "<<" (EBinOp "<<" (EVar "isLabel") (EVar "toList")) (EVar "toChars"))) (EApp (EApp (EVar "filterMap") (EBinOp "<<" (EVar "head") (EApp (EVar "split") (ELit (LString " "))))) (EApp (EApp (EVar "split") (ELit (LString ", "))) (EVar "atoms"))))))))
(DTypeSig false "isLabel" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "isLabel" ((PCons (PVar "c") PWild)) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z")))))
(DFunDef false "isLabel" ((PList)) (EVar "False"))
(DData Private "Origin" () ((variant "Origin" (ConNamed (field "orName" (TyCon "String")) (field "orAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "orCall" (TyApp (TyCon "Option") (TyCon "Expr")))))) ())
(DTypeSig false "originHelp" (TyFun (TyCon "Scope") (TyFun (TyCon "TcDiag") (TyCon "TcDiag"))))
(DFunDef false "originHelp" ((PVar "scope") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind")))) (EBlock (DoLet false false (PVar "labels") (EApp (EVar "labelsReported") (EVar "d"))) (DoLet false false (PVar "alone") (EBinOp "&&" (EApp (EVar "isNone") (EVar "help")) (EApp (EApp (EVar "endsWith") (ELit (LString "> is allowed"))) (EVar "msg")))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EVar "sourceOf") (EVar "scope")) (EVar "loc")) (EVar "alone"))) (EVar "labels")) (arm (PList) () (EVar "d")) (arm (PVar "found") () (EBlock (DoLet false false (PVar "note") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EApp (EApp (EVar "map") (EApp (EVar "sentence") (EApp (EVar "length") (EVar "labels")))) (EApp (EVar "bySource") (EVar "found"))))) (DoLet false false (PVar "both") (EApp (EApp (EApp (EVar "option") (EVar "note")) (ELam ((PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))) (EVar "help"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "loc"))) (EVar "msg")) (EApp (EVar "Some") (EVar "both"))) (EVar "fix")) (EVar "behind")))))))))
(DFunDef false "originHelp" (PWild (PVar "d")) (EVar "d"))
(DData Private "Source" () ((variant "Source" (ConNamed (field "soLabels" (TyApp (TyCon "List") (TyCon "String"))) (field "soFrom" (TyCon "String")) (field "soRefusedBy" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "sourceOf" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Source")))))))
(DFunDef false "sourceOf" ((PVar "scope") (PVar "loc") (PVar "alone") (PVar "label")) (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "at") (PVar "calls")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "originOn") (EVar "scope")) (EVar "label")) (EVar "at")) (EVar "calls"))) (ELam ((PVar "origin")) (EIf (EApp (EApp (EApp (EVar "namesItself") (EVar "scope")) (EVar "loc")) (EVar "origin")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Source" ((fa "soLabels" (EListLit (EVar "label"))) (fa "soFrom" (EApp (EApp (EApp (EVar "originName") (EVar "scope")) (EVar "label")) (EVar "origin"))) (fa "soRefusedBy" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refusedBy") (EVar "scope")) (EVar "alone")) (EVar "owner")) (EVar "body")) (EVar "at")) (EVar "calls")) (EVar "origin"))))))))))))) (EFieldAccess (EVar "scope") "scBodies")))
(DTypeSig false "bySource" (TyFun (TyApp (TyCon "List") (TyCon "Source")) (TyApp (TyCon "List") (TyCon "Source"))))
(DFunDef false "bySource" ((PList)) (EListLit))
(DFunDef false "bySource" ((PCons (PVar "s") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "same") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "o")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "o") "soFrom") (EFieldAccess (EVar "s") "soFrom")) (EBinOp "==" (EFieldAccess (EVar "o") "soRefusedBy") (EFieldAccess (EVar "s") "soRefusedBy"))))) (EVar "rest"))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "s") ((fa "soLabels" (EBinOp "++" (EFieldAccess (EVar "s") "soLabels") (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "soLabels"))) (EVar "same")))))) (EApp (EVar "bySource") (EVar "others"))))))
(DTypeSig false "sentence" (TyFun (TyCon "Int") (TyFun (TyCon "Source") (TyCon "String"))))
(DFunDef false "sentence" ((PVar "total") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "what") (PVar "comes") (PVar "them")) (EMatch (EFieldAccess (EVar "source") "soLabels") (arm (PList (PVar "label")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "`"))) (ELit (LString "comes")) (ELit (LString "it")))) (arm (PVar "labels") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "labels")) (EVar "total")) (EBinOp ">" (EVar "total") (ELit (LInt 3)))))) (ETuple (ELit (LString "these effects")) (ELit (LString "come")) (ELit (LString "them")))) (arm (PVar "labels") () (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`"))))) (EVar "labels"))) (ELit (LString "come")) (ELit (LString "them")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "comes"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "source") "soFrom"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "by")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EVar "by"))) (ELit (LString " does not allow "))) (EApp (EVar "$core.display") (EVar "them"))) (ELit (LString " there"))))) (EFieldAccess (EVar "source") "soRefusedBy")))) (ELit (LString ""))))))
(DTypeSig false "namesItself" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Origin") (TyCon "Bool")))))
(DFunDef false "namesItself" ((PVar "scope") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (PVar "origin")) (EMatch (EFieldAccess (EVar "origin") "orAt") (arm (PCon "Some" (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "==" (EVar "c") (EVar "col"))) (EApp (EVar "isNone") (EApp (EApp (EVar "bodyOf") (EVar "scope")) (EFieldAccess (EVar "origin") "orName"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "bodyOf" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "bodyOf" ((PVar "scope") (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "scope") "scSigned")) (EVar "None") (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EVar "owner") (arm (PCon "OwnerClause" (PVar "n") PWild) ((GBool (EBinOp "==" (EVar "n") (EVar "name")))) (EApp (EVar "Some") (EVar "body"))) (arm (PCon "OwnerLetGroup" (PVar "n") PWild) ((GBool (EBinOp "==" (EVar "n") (EVar "name")))) (EApp (EVar "Some") (EVar "body"))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "scope") "scBodies"))))
(DTypeSig false "originName" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyCon "Origin") (TyCon "String")))))
(DFunDef false "originName" ((PVar "scope") (PVar "label") (PVar "origin")) (EBlock (DoLet false false (PVar "through") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bodyOf") (EVar "scope")) (EFieldAccess (EVar "origin") "orName"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "occurrenceWith") (EVar "scope")) (EVar "label")) (EListLit (EFieldAccess (EVar "origin") "orName"))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "inner") PWild) () (EApp (EVar "Some") (EVar "inner"))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "origin") "orName"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", through `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "through")))) (ELit (LString ""))))))
(DTypeSig false "refusedBy" (TyFun (TyCon "Scope") (TyFun (TyCon "Bool") (TyFun (TyCon "BodyOwner") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Origin") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "refusedBy" ((PVar "scope") (PVar "alone") (PVar "owner") (PVar "body") (PVar "at") (PVar "calls") (PVar "origin")) (EMatch (ETuple (EFieldAccess (EVar "origin") "orCall") (EVar "calls") (EVar "owner")) (arm (PTuple (PCon "None") (PCons (PVar "call") PWild) PWild) ((GBool (EApp (EVar "isSome") (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "at")))))) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (ELit (LString "the type of `")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "`"))))) (EApp (EVar "headName") (EVar "call")))) (arm (PTuple (PCon "Some" (PVar "call")) PWild (PCon "OwnerClause" (PVar "name") PWild)) ((GBool (EBinOp "&&" (EBinOp "&&" (EVar "alone") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "scope") "scSigned"))) (EApp (EApp (EVar "isValueOf") (EVar "call")) (EVar "body"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isValueOf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isValueOf" ((PVar "call") (PVar "body")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "call")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "endsIn") (EBinOp "<<" (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "locEq") (EVar "at"))) (EVar "exprSpanLoc"))) (EVar "body"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "originOn" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Origin")))))))
(DFunDef false "originOn" ((PVar "scope") (PVar "label") (PVar "at") (PVar "calls")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "loc"))) (ERecordCreate "Origin" ((fa "orName" (EVar "name")) (fa "orAt" (EVar "loc")) (fa "orCall" (EVar "None")))))) (EApp (EApp (EApp (EApp (EVar "occurrenceWith") (EVar "scope")) (EVar "label")) (EListLit)) (EVar "at")))) (DoLet false true (PVar "around") (ELam (PWild) (EApp (EApp (EVar "findMap") (ELam ((PVar "call")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headName") (EVar "call"))) (ELam ((PVar "name")) (EIf (EApp (EApp (EApp (EVar "hasLabel") (EVar "scope")) (EVar "label")) (EVar "name")) (EApp (EVar "Some") (ERecordCreate "Origin" ((fa "orName" (EVar "name")) (fa "orAt" (EApp (EVar "headLoc") (EVar "call"))) (fa "orCall" (EApp (EVar "Some") (EVar "call")))))) (EVar "None")))))) (EVar "calls")))) (DoExpr (EMatch (EVar "here") (arm (PCon "None") () (EApp (EVar "around") (ELit LUnit))) (arm (PVar "found") () (EVar "found"))))))
(DTypeSig false "occurrenceWith" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "occurrenceWith" ((PVar "scope") (PVar "label") (PVar "skipped") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "ELoc" (PVar "loc") (PVar "e"))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "loc"))) (EVar "e"))) (clause ((PVar "at") (PVar "e")) (EMatch (EApp (EVar "globalName") (EVar "e")) (arm (PCon "Some" (PVar "name")) () (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EVar "skipped"))) (EApp (EApp (EApp (EVar "hasLabel") (EVar "scope")) (EVar "label")) (EVar "name"))) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "at"))) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EVar "findMap") (EApp (EVar "go") (EVar "None"))) (EApp (EVar "childExprs") (EVar "e")))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "e0"))))
(DTypeSig false "globalName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "globalName" ((PCon "ERef" PWild (PCon "Local" PWild))) (EVar "None"))
(DFunDef false "globalName" ((PCon "EDictAt" PWild (PCon "Local" PWild) PWild)) (EVar "None"))
(DFunDef false "globalName" ((PVar "e")) (EMatch (EApp (EVar "occurrenceName") (EVar "e")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (ELit (LString "$"))) (EVar "name"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "hasLabel" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "hasLabel" ((PVar "scope") (PVar "label") (PVar "name")) (EMatch (EApp (EFieldAccess (EVar "scope") "scTypeOf") (EVar "name")) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) () (EApp (EApp (EVar "any") (EApp (EVar "rowHas") (EVar "label"))) (EApp (EVar "rowsGiven") (EVar "t")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "rowHas" (TyFun (TyCon "String") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "rowHas" ((PVar "label") (PVar "row")) (EBlock (DoLet false false (PVar "atoms") (EApp (EVar "effrowLabels") (EVar "row"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "a")) (EBinOp "==" (EApp (EVar "atomLabel") (EVar "a")) (EVar "label")))) (EVar "atoms")) (EApp (EApp (EVar "contains") (EVar "label")) (EApp (EVar "labelsIn") (EApp (EVar "renderAtoms") (EVar "atoms"))))))))
(DTypeSig false "rowsGiven" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "EffRow"))))
(DFunDef false "rowsGiven" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "::" (EVar "row") (EApp (EVar "rowsGiven") (EVar "result")))) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EBinOp "++" (EApp (EVar "rowsGiven") (EVar "f")) (EApp (EVar "rowsGiven") (EVar "x")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "rowsGiven") (EVar "inner"))) (arm (PCon "TEff" (PVar "row")) () (EListLit (EVar "row"))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig false "pathTo" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "pathTo" ((PVar "loc") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PVar "calls") (PVar "e")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "e")) (arm (PCon "Some" (PVar "span")) ((GBool (EApp (EApp (EVar "locEq") (EVar "span")) (EVar "loc")))) (EBinOp "::" (EVar "e") (EVar "calls"))) (arm (PCon "Some" (PVar "span")) ((GBool (EApp (EApp (EVar "locWithin") (EVar "span")) (EVar "loc")))) (EApp (EApp (EVar "inside") (EVar "calls")) (EApp (EVar "stripLocE") (EVar "e")))) (arm PWild () (EListLit))))) (lgb "inside" (clause ((PVar "calls") (PAs "e" (PCon "EApp" PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EVar "go") (EVar "calls")) (EVar "hd")) (arm (PList) () (EApp (EVar "firstPath") (EApp (EApp (EVar "map") (EApp (EVar "go") (EBinOp "::" (EVar "e") (EVar "calls")))) (EVar "args")))) (arm (PVar "found") () (EVar "found")))))) (clause ((PVar "calls") (PVar "e")) (EApp (EVar "firstPath") (EApp (EApp (EVar "map") (EApp (EVar "go") (EVar "calls"))) (EApp (EVar "childExprs") (EVar "e"))))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "body"))))
(DTypeSig false "spine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "spine" ((PVar "e") (PVar "args")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "spine") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (arm PWild () (ETuple (EVar "e") (EVar "args")))))
(DTypeSig false "firstPath" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "firstPath" ((PVar "paths")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "find") (EVar "isNonEmptyL")) (EVar "paths"))))
(DTypeSig false "headName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headName" ((PVar "call")) (EApp (EVar "globalName") (EApp (EVar "stripLocE") (EApp (EVar "fst") (EApp (EApp (EVar "spine") (EVar "call")) (EListLit))))))
(DTypeSig false "headLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "headLoc" ((PVar "call")) (EApp (EVar "exprSpanLoc") (EApp (EVar "fst") (EApp (EApp (EVar "spine") (EVar "call")) (EListLit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "locWithin" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "endsIn" false) (mem "occurrenceName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "locEq" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false) (mem "atomLabel" false) (mem "effrowLabels" false) (mem "renderAtoms" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Loc" true) (mem "NameRef" true) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "isNonEmptyL" false) (mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "partition" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "split" false) (mem "stripPrefix" false) (mem "toChars" false))))
(DUse false (UseAlias ("string") "S"))
(DTypeSig true "effectOriginHelps" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "effectOriginHelps" ((PVar "typeOf") (PVar "decls") (PVar "diags")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EApp (EVar "isNonEmptyL") (EApp (EVar "labelsReported") (EVar "d"))))) (EVar "diags")) (EBlock (DoLet false false (PVar "scope") (ERecordCreate "Scope" ((fa "scBodies" (EApp (EApp (EDictApp "flatMap") (EVar "declBodies")) (EVar "decls"))) (fa "scSigned" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "signedNames")) (EVar "decls"))) (EVar "omEmpty"))) (fa "scTypeOf" (EVar "typeOf"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "originHelp") (EVar "scope"))) (EVar "diags")))) (EVar "diags")))
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scBodies" (TyApp (TyCon "List") (TyCon "DeclBody"))) (field "scSigned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scTypeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))) ())
(DTypeSig false "signedNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "signedNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "signedNames") (EVar "d")))
(DFunDef false "signedNames" ((PCon "DTypeSig" PWild (PVar "name") PWild PWild)) (EListLit (EVar "name")))
(DFunDef false "signedNames" (PWild) (EListLit))
(DTypeSig false "labelsReported" (TyFun (TyCon "TcDiag") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "labelsReported" ((PCon "TcDiag" (PCon "TEffectLeak") PWild PWild (PVar "msg") PWild PWild PWild)) (EMatch (EApp (EApp (EVar "split") (ELit (LString "> where only <"))) (EVar "msg")) (arm (PList (PVar "before") (PVar "after")) () (EBlock (DoLet false false (PVar "performed") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "labelsIn")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "performs <"))) (EVar "before")))) (DoExpr (EApp (EApp (EVar "labelsBeyond") (EVar "performed")) (EApp (EVar "rowText") (EVar "after")))))) (arm PWild () (EListLit))))
(DFunDef false "labelsReported" ((PCon "TcDiag" (PCon "TEffectIndexMismatch") PWild PWild (PVar "msg") PWild PWild PWild)) (EMatch (EApp (EApp (EMethodRef "map") (EApp (EVar "split") (ELit (LString "> vs <")))) (EApp (EApp (EVar "stripPrefix") (ELit (LString "effect index mismatch: <"))) (EVar "msg"))) (arm (PCon "Some" (PList (PVar "one") (PVar "rest"))) () (EBlock (DoLet false false (PVar "other") (EApp (EVar "rowText") (EVar "rest"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "labelsBeyond") (EApp (EVar "labelsIn") (EVar "one"))) (EVar "other")) (EApp (EApp (EVar "labelsBeyond") (EApp (EVar "labelsIn") (EVar "other"))) (EVar "one")))))) (arm PWild () (EListLit))))
(DFunDef false "labelsReported" (PWild) (EListLit))
(DTypeSig false "labelsBeyond" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "labelsBeyond" ((PVar "labels") (PVar "row")) (EBlock (DoLet false false (PVar "held") (EApp (EVar "labelsIn") (EVar "row"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "l")) (EVar "held"))))) (EVar "labels")))))
(DTypeSig false "rowText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowText" ((PVar "text")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString ">"))) (EVar "text")))))
(DTypeSig false "labelsIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "labelsIn" ((PVar "row")) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString " | "))) (EVar "row"))))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EBinOp "<<" (EVar "isLabel") (EMethodRef "toList")) (EVar "toChars"))) (EApp (EApp (EMethodRef "filterMap") (EBinOp "<<" (EVar "head") (EApp (EVar "split") (ELit (LString " "))))) (EApp (EApp (EVar "split") (ELit (LString ", "))) (EVar "atoms"))))))))
(DTypeSig false "isLabel" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Bool")))
(DFunDef false "isLabel" ((PCons (PVar "c") PWild)) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z")))))
(DFunDef false "isLabel" ((PList)) (EVar "False"))
(DData Private "Origin" () ((variant "Origin" (ConNamed (field "orName" (TyCon "String")) (field "orAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "orCall" (TyApp (TyCon "Option") (TyCon "Expr")))))) ())
(DTypeSig false "originHelp" (TyFun (TyCon "Scope") (TyFun (TyCon "TcDiag") (TyCon "TcDiag"))))
(DFunDef false "originHelp" ((PVar "scope") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind")))) (EBlock (DoLet false false (PVar "labels") (EApp (EVar "labelsReported") (EVar "d"))) (DoLet false false (PVar "alone") (EBinOp "&&" (EApp (EVar "isNone") (EVar "help")) (EApp (EApp (EVar "endsWith") (ELit (LString "> is allowed"))) (EVar "msg")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EVar "sourceOf") (EVar "scope")) (EVar "loc")) (EVar "alone"))) (EVar "labels")) (arm (PList) () (EVar "d")) (arm (PVar "found") () (EBlock (DoLet false false (PVar "note") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "sentence") (EApp (EMethodRef "length") (EVar "labels")))) (EApp (EVar "bySource") (EVar "found"))))) (DoLet false false (PVar "both") (EApp (EApp (EApp (EVar "option") (EVar "note")) (ELam ((PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))) (EVar "help"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "loc"))) (EVar "msg")) (EApp (EVar "Some") (EVar "both"))) (EVar "fix")) (EVar "behind")))))))))
(DFunDef false "originHelp" (PWild (PVar "d")) (EVar "d"))
(DData Private "Source" () ((variant "Source" (ConNamed (field "soLabels" (TyApp (TyCon "List") (TyCon "String"))) (field "soFrom" (TyCon "String")) (field "soRefusedBy" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "sourceOf" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Source")))))))
(DFunDef false "sourceOf" ((PVar "scope") (PVar "loc") (PVar "alone") (PVar "label")) (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "at") (PVar "calls")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "originOn") (EVar "scope")) (EVar "label")) (EVar "at")) (EVar "calls"))) (ELam ((PVar "origin")) (EIf (EApp (EApp (EApp (EVar "namesItself") (EVar "scope")) (EVar "loc")) (EVar "origin")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Source" ((fa "soLabels" (EListLit (EVar "label"))) (fa "soFrom" (EApp (EApp (EApp (EVar "originName") (EVar "scope")) (EVar "label")) (EVar "origin"))) (fa "soRefusedBy" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refusedBy") (EVar "scope")) (EVar "alone")) (EVar "owner")) (EVar "body")) (EVar "at")) (EVar "calls")) (EVar "origin"))))))))))))) (EFieldAccess (EVar "scope") "scBodies")))
(DTypeSig false "bySource" (TyFun (TyApp (TyCon "List") (TyCon "Source")) (TyApp (TyCon "List") (TyCon "Source"))))
(DFunDef false "bySource" ((PList)) (EListLit))
(DFunDef false "bySource" ((PCons (PVar "s") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "same") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "o")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "o") "soFrom") (EFieldAccess (EVar "s") "soFrom")) (EBinOp "==" (EFieldAccess (EVar "o") "soRefusedBy") (EFieldAccess (EVar "s") "soRefusedBy"))))) (EVar "rest"))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "s") ((fa "soLabels" (EBinOp "++" (EFieldAccess (EVar "s") "soLabels") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "soLabels"))) (EVar "same")))))) (EApp (EVar "bySource") (EVar "others"))))))
(DTypeSig false "sentence" (TyFun (TyCon "Int") (TyFun (TyCon "Source") (TyCon "String"))))
(DFunDef false "sentence" ((PVar "total") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "what") (PVar "comes") (PVar "them")) (EMatch (EFieldAccess (EVar "source") "soLabels") (arm (PList (PVar "label")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "`"))) (ELit (LString "comes")) (ELit (LString "it")))) (arm (PVar "labels") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "labels")) (EVar "total")) (EBinOp ">" (EVar "total") (ELit (LInt 3)))))) (ETuple (ELit (LString "these effects")) (ELit (LString "come")) (ELit (LString "them")))) (arm (PVar "labels") () (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`"))))) (EVar "labels"))) (ELit (LString "come")) (ELit (LString "them")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "comes"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "source") "soFrom"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "by")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EVar "by"))) (ELit (LString " does not allow "))) (EApp (EVar "$core.display") (EVar "them"))) (ELit (LString " there"))))) (EFieldAccess (EVar "source") "soRefusedBy")))) (ELit (LString ""))))))
(DTypeSig false "namesItself" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Origin") (TyCon "Bool")))))
(DFunDef false "namesItself" ((PVar "scope") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (PVar "origin")) (EMatch (EFieldAccess (EVar "origin") "orAt") (arm (PCon "Some" (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "==" (EVar "c") (EVar "col"))) (EApp (EVar "isNone") (EApp (EApp (EVar "bodyOf") (EVar "scope")) (EFieldAccess (EVar "origin") "orName"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "bodyOf" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "bodyOf" ((PVar "scope") (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "scope") "scSigned")) (EVar "None") (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EVar "owner") (arm (PCon "OwnerClause" (PVar "n") PWild) ((GBool (EBinOp "==" (EVar "n") (EVar "name")))) (EApp (EVar "Some") (EVar "body"))) (arm (PCon "OwnerLetGroup" (PVar "n") PWild) ((GBool (EBinOp "==" (EVar "n") (EVar "name")))) (EApp (EVar "Some") (EVar "body"))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "scope") "scBodies"))))
(DTypeSig false "originName" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyCon "Origin") (TyCon "String")))))
(DFunDef false "originName" ((PVar "scope") (PVar "label") (PVar "origin")) (EBlock (DoLet false false (PVar "through") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bodyOf") (EVar "scope")) (EFieldAccess (EVar "origin") "orName"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "occurrenceWith") (EVar "scope")) (EVar "label")) (EListLit (EFieldAccess (EVar "origin") "orName"))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "inner") PWild) () (EApp (EVar "Some") (EVar "inner"))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "origin") "orName"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", through `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "through")))) (ELit (LString ""))))))
(DTypeSig false "refusedBy" (TyFun (TyCon "Scope") (TyFun (TyCon "Bool") (TyFun (TyCon "BodyOwner") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Origin") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "refusedBy" ((PVar "scope") (PVar "alone") (PVar "owner") (PVar "body") (PVar "at") (PVar "calls") (PVar "origin")) (EMatch (ETuple (EFieldAccess (EVar "origin") "orCall") (EVar "calls") (EVar "owner")) (arm (PTuple (PCon "None") (PCons (PVar "call") PWild) PWild) ((GBool (EApp (EVar "isSome") (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "at")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (ELit (LString "the type of `")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "`"))))) (EApp (EVar "headName") (EVar "call")))) (arm (PTuple (PCon "Some" (PVar "call")) PWild (PCon "OwnerClause" (PVar "name") PWild)) ((GBool (EBinOp "&&" (EBinOp "&&" (EVar "alone") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "scope") "scSigned"))) (EApp (EApp (EVar "isValueOf") (EVar "call")) (EVar "body"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isValueOf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isValueOf" ((PVar "call") (PVar "body")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "call")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "endsIn") (EBinOp "<<" (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "locEq") (EVar "at"))) (EVar "exprSpanLoc"))) (EVar "body"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "originOn" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyCon "Origin")))))))
(DFunDef false "originOn" ((PVar "scope") (PVar "label") (PVar "at") (PVar "calls")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "loc"))) (ERecordCreate "Origin" ((fa "orName" (EVar "name")) (fa "orAt" (EVar "loc")) (fa "orCall" (EVar "None")))))) (EApp (EApp (EApp (EApp (EVar "occurrenceWith") (EVar "scope")) (EVar "label")) (EListLit)) (EVar "at")))) (DoLet false true (PVar "around") (ELam (PWild) (EApp (EApp (EVar "findMap") (ELam ((PVar "call")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headName") (EVar "call"))) (ELam ((PVar "name")) (EIf (EApp (EApp (EApp (EVar "hasLabel") (EVar "scope")) (EVar "label")) (EVar "name")) (EApp (EVar "Some") (ERecordCreate "Origin" ((fa "orName" (EVar "name")) (fa "orAt" (EApp (EVar "headLoc") (EVar "call"))) (fa "orCall" (EApp (EVar "Some") (EVar "call")))))) (EVar "None")))))) (EVar "calls")))) (DoExpr (EMatch (EVar "here") (arm (PCon "None") () (EApp (EVar "around") (ELit LUnit))) (arm (PVar "found") () (EVar "found"))))))
(DTypeSig false "occurrenceWith" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))))
(DFunDef false "occurrenceWith" ((PVar "scope") (PVar "label") (PVar "skipped") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "ELoc" (PVar "loc") (PVar "e"))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "loc"))) (EVar "e"))) (clause ((PVar "at") (PVar "e")) (EMatch (EApp (EVar "globalName") (EVar "e")) (arm (PCon "Some" (PVar "name")) () (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EVar "skipped"))) (EApp (EApp (EApp (EVar "hasLabel") (EVar "scope")) (EVar "label")) (EVar "name"))) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "at"))) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EVar "findMap") (EApp (EVar "go") (EVar "None"))) (EApp (EVar "childExprs") (EVar "e")))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "e0"))))
(DTypeSig false "globalName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "globalName" ((PCon "ERef" PWild (PCon "Local" PWild))) (EVar "None"))
(DFunDef false "globalName" ((PCon "EDictAt" PWild (PCon "Local" PWild) PWild)) (EVar "None"))
(DFunDef false "globalName" ((PVar "e")) (EMatch (EApp (EVar "occurrenceName") (EVar "e")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "S.contains") (ELit (LString "$"))) (EVar "name"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "hasLabel" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "hasLabel" ((PVar "scope") (PVar "label") (PVar "name")) (EMatch (EApp (EFieldAccess (EVar "scope") "scTypeOf") (EVar "name")) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) () (EApp (EApp (EDictApp "any") (EApp (EVar "rowHas") (EVar "label"))) (EApp (EVar "rowsGiven") (EVar "t")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "rowHas" (TyFun (TyCon "String") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "rowHas" ((PVar "label") (PVar "row")) (EBlock (DoLet false false (PVar "atoms") (EApp (EVar "effrowLabels") (EVar "row"))) (DoExpr (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "a")) (EBinOp "==" (EApp (EVar "atomLabel") (EVar "a")) (EVar "label")))) (EVar "atoms")) (EApp (EApp (EVar "contains") (EVar "label")) (EApp (EVar "labelsIn") (EApp (EVar "renderAtoms") (EVar "atoms"))))))))
(DTypeSig false "rowsGiven" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "EffRow"))))
(DFunDef false "rowsGiven" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "::" (EVar "row") (EApp (EVar "rowsGiven") (EVar "result")))) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EBinOp "++" (EApp (EVar "rowsGiven") (EVar "f")) (EApp (EVar "rowsGiven") (EVar "x")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "rowsGiven") (EVar "inner"))) (arm (PCon "TEff" (PVar "row")) () (EListLit (EVar "row"))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig false "pathTo" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "pathTo" ((PVar "loc") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PVar "calls") (PVar "e")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "e")) (arm (PCon "Some" (PVar "span")) ((GBool (EApp (EApp (EVar "locEq") (EVar "span")) (EVar "loc")))) (EBinOp "::" (EVar "e") (EVar "calls"))) (arm (PCon "Some" (PVar "span")) ((GBool (EApp (EApp (EVar "locWithin") (EVar "span")) (EVar "loc")))) (EApp (EApp (EVar "inside") (EVar "calls")) (EApp (EVar "stripLocE") (EVar "e")))) (arm PWild () (EListLit))))) (lgb "inside" (clause ((PVar "calls") (PAs "e" (PCon "EApp" PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "spine") (EVar "e")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EVar "go") (EVar "calls")) (EVar "hd")) (arm (PList) () (EApp (EVar "firstPath") (EApp (EApp (EMethodRef "map") (EApp (EVar "go") (EBinOp "::" (EVar "e") (EVar "calls")))) (EVar "args")))) (arm (PVar "found") () (EVar "found")))))) (clause ((PVar "calls") (PVar "e")) (EApp (EVar "firstPath") (EApp (EApp (EMethodRef "map") (EApp (EVar "go") (EVar "calls"))) (EApp (EVar "childExprs") (EVar "e"))))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "body"))))
(DTypeSig false "spine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "spine" ((PVar "e") (PVar "args")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "spine") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (arm PWild () (ETuple (EVar "e") (EVar "args")))))
(DTypeSig false "firstPath" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "firstPath" ((PVar "paths")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EDictApp "find") (EVar "isNonEmptyL")) (EVar "paths"))))
(DTypeSig false "headName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headName" ((PVar "call")) (EApp (EVar "globalName") (EApp (EVar "stripLocE") (EApp (EVar "fst") (EApp (EApp (EVar "spine") (EVar "call")) (EListLit))))))
(DTypeSig false "headLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "headLoc" ((PVar "call")) (EApp (EVar "exprSpanLoc") (EApp (EVar "fst") (EApp (EApp (EVar "spine") (EVar "call")) (EListLit)))))
