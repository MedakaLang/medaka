# META
source_lines=405
stages=DESUGAR,MARK
# SOURCE
-- Written effect parameters decoded against declared domains, without inference state.
import frontend.ast.{EffParamTy(..), TyConOrigin(..), writtenTerms}
import types.effect_domain.{
  Param(..), canonParam, orderKey, subTopOf, productPrimaryLift, productOver
}
import types.effect_rows.{
  EffLabel(..), Atom, labelKey, builtinLabel, atomWith, effLabelName,
  effLabelOrigin, hostLabels, originPhraseIn
}
import support.util.{
  allList, anyList, sortUniqS, filterList, contains, escStr, initList, joinWith,
  lookupAssoc
}
import string.{split}
import list.{filterMap}

-- `dtopFor` over the effect domains [domains] a drive left (`doEffectDomains`).
export
dtopIn : List (String, Param) -> EffLabel -> Param
dtopIn domains label = domainTop (lookupAssoc (labelKey label) domains)

-- The top of the domain a label is registered with; an atomic label's is the unit.
export
domainTop : Option Param -> Param
domainTop (Some (PPrefix None)) = PPrefix None
domainTop (Some (PPath None)) = PPath None
domainTop (Some (PProgram None)) = PProgram None
domainTop (Some (PSet None)) = PSet None
domainTop (Some (p@(PProduct _))) = p
domainTop _ = PUnit

-- lift one of the language's own labels to its ⊤-param atom, under the effect
-- domains [domains] (`doEffectDomains` of the drive that registered them; `[]`
-- before any drive)
export
atomOfLabel : List (String, Param) -> String -> Atom
atomOfLabel domains l =
  atomWith (builtinLabel l) (dtopIn domains (builtinLabel l))

export
writtenParam : Param -> EffParamTy -> Param
writtenParam top EPTop = top
writtenParam (PPrefix None) (EPLit s) = canonParam (PPrefix (Some s))
writtenParam (PPath None) (EPLit s) = canonParam (PPath (Some s))
writtenParam (PProgram None) (EPLit s) = canonParam (PProgram (Some s))
writtenParam (PSet None) (EPLit s) = PSet (Some [s])
writtenParam (PSet None) (EPSet xs) = PSet (Some (sortUniqS xs))
writtenParam (PProduct schema) (EPLit s) = productPrimaryLift schema s
writtenParam (PProduct schema) (EPProduct axes) =
  productOver schema (map writtenAxis axes)
writtenParam top _ = top

-- An axis as the schema check reads it: a named argument stands for any
-- value of its axis, and its binder is checked where it is bound.
checkedAxis : List (String, Param) -> (String, EffParamTy) -> (String, Param)
checkedAxis schema (name, term) =
  if standsForAuthority term then
    (name, option PUnit subTopOf (lookupAssoc name schema))
  else
    writtenAxis (name, term)

export
writtenAxis : (String, EffParamTy) -> (String, Param)
writtenAxis (name, EPLit s) = (name, PPrefix (Some s))
writtenAxis (name, EPSet xs) = (name, PSet (Some (sortUniqS xs)))
writtenAxis (name, _) = (name, PUnit)

-- A written Prefix element is any non-empty string.  A trailing `*` makes it a
-- pattern; without one it is an exact element and admits only itself, so no
-- delimiter is needed to keep a sibling host or path out.  The empty string is
-- the prefix of everything and would silently mean the whole domain.
prefixPatternOk : String -> Bool
prefixPatternOk s = stringLength s > 0

-- The problems a written parameter's elements have where a row, a qualifier or
-- an authority argument of the source spells them.  Only a pattern has a `*`,
-- and only as its last character (EFFECTS-SEMANTICS §2.3).  A Set's members are
-- names, where `*` is an ordinary character.  A policy and a manifest are not
-- judged here: an element derived from a value may hold a `*`, since a file name
-- can, and a manifest is accepted back as a policy.
export
wildcardProblems : Param -> EffParamTy -> List String
wildcardProblems (PPrefix None | PPath None | PProgram None) (EPLit pat) =
  wildcardProblem "" pat
wildcardProblems (PProduct ((name, PPrefix _) :: _)) (EPLit pat) =
  wildcardProblem "\{name} " pat
wildcardProblems (PProduct _) (EPProduct axes) =
  flatMap
    ((name, value) => match value
      EPLit pat => wildcardProblem "\{name} " pat
      _ => [])
    axes
wildcardProblems _ _ = []

wildcardProblem : String -> String -> List String
wildcardProblem axis pat = match stringIndexOf "*" pat
  Some at if at < stringLength pat - 1 =>
    let begins = escStr (stringSlice 0 at pat ++ "*")
    let whole =
      if at == 0 then
        "every \{axis}element"
      else
        "every \{axis}element that begins with \{escStr (stringSlice 0 at pat)}"
    [
      "\{axis}element \{escStr pat} has a `*` before its last character, where it matches nothing but itself; write \{begins} for \{whole}, or write out each exact element, such as \{escStr (exampleOf pat)}",
    ]
  _ => []

-- [pat] with a name in the place of each run of `*`.
exampleOf : String -> String
exampleOf pat = joinWith "x" (starless (split "*" pat))

starless : List String -> List String
starless (first :: rest) =
  first :: filterList (/= "") (initList rest) ++ lastPart rest
starless [] = []

lastPart : List String -> List String
lastPart [] = []
lastPart [part] = [part]
lastPart (_ :: rest) = lastPart rest

-- v2 Stage 2a: diagnostic for a rejected written effect param.
export
effectParamFault : String -> String -> String
effectParamFault name why = "invalid effect parameter on <\{name}>: \{why}"

-- `effectParamFault` at a use of [label] in the module [here], `""` in none.  It says
-- whose the label is when the language has one of that spelling too.
export
effectParamMsg : String -> EffLabel -> String -> String
effectParamMsg here label why =
  effectParamFault (effLabelName label) why ++ hostNamesakeClause here label

-- Whose [label] is, to end a report about the module [here] that names it, when the
-- language has one of that spelling too.
export
hostNamesakeClause : String -> EffLabel -> String
hostNamesakeClause here label =
  let name = effLabelName label
  if standsForHostLabel label then
    "; this `\{name}` comes from \{originPhraseIn here (effLabelOrigin label)} and is not the language's own `\{name}`"
  else
    ""

-- Whether [label] is a module's own under the spelling of one of the language's.
export
standsForHostLabel : EffLabel -> Bool
standsForHostLabel (EffLabel name (OriginModule _)) =
  name == "FFI" || contains name hostLabels
standsForHostLabel _ = False

-- The refusal for an empty Prefix element, parameterized by the noun (`pattern`
-- for a top-level Prefix param, `<axis> pattern` for a product axis).
prefixPatternErrMsg : String -> String
prefixPatternErrMsg noun =
  "\{noun} is empty; name the element, or write the bare label for the whole domain"

-- The problems a written parameter has as an element of the domain whose top
-- is [top], each a message; empty when it is an element.  One rule for every
-- consumer: the typechecker reports them at the atom, and a policy entry that
-- has any is refused, so a policy is read exactly as a source atom is.  A `*` inside an element is refused in source alone
-- (`wildcardProblems`).
export
effectParamProblems : EffLabel -> Param -> EffParamTy -> List String
effectParamProblems l PUnit (EPName _) = [atomicLabelParamText l]
effectParamProblems _ _ (EPName _) = []
effectParamProblems _ _ EPTop = []
-- An alias's argument is an element of its parameter's domain, and is judged there
-- (`authArgOf`).
effectParamProblems _ _ (EPArg _ _ _ _) = []
effectParamProblems l (PPrefix None) (EPLit pat) =
  prefixLiteralProblems (effLabelName l) pat
effectParamProblems l (PPath None) (EPLit pat) =
  prefixLiteralProblems (effLabelName l) pat
effectParamProblems l (PProgram None) (EPLit pat) =
  prefixLiteralProblems (effLabelName l) pat
effectParamProblems _ (PSet None) (EPLit _) = []
-- A bare literal on a Product label lifts into the first axis as the
-- domain does (`productPrimaryLift`): a prefix pattern for a Prefix axis, a
-- one-element set for a Set axis.
effectParamProblems _l (PProduct schema) (EPLit pat) =
  primaryLiteralProblems schema pat
    ++ productAxesProblems schema (productPrimaryLift schema pat)
effectParamProblems l _ (EPLit _) = [atomicLabelParamText l]
-- A set's size is a bound's business (`writtenSetProblem`), checked with the
-- other elements its label writes.
effectParamProblems _ (PSet None) (EPSet _) = []
effectParamProblems l (PPrefix None) (EPSet _) =
  ["label `\{effLabelName l}` takes a prefix pattern, not a set"]
effectParamProblems l (PPath None) (EPSet _) =
  ["label `\{effLabelName l}` takes a prefix pattern, not a set"]
effectParamProblems l (PProgram None) (EPSet _) =
  ["label `\{effLabelName l}` takes a prefix pattern, not a set"]
effectParamProblems l (PProduct _) (EPSet _) = [
  "label `\{effLabelName l}` takes named axes such as `Host=... Method=...`, not a bare set",
]
effectParamProblems l _ (EPSet _) = [atomicLabelParamText l]
effectParamProblems _ (PProduct schema) (EPProduct axes) =
  map repeatedAxisText (repeatedNames (map fst axes) [])
    ++ productAxesProblems schema (PProduct (map (checkedAxis schema) axes))
effectParamProblems l PUnit (EPProduct _) = [atomicLabelParamText l]
effectParamProblems l _ (EPProduct _) =
  ["label `\{effLabelName l}` is not a product domain and takes no axes"]
-- A qualifier's labelled literal is read as its label's own parameter
-- (`unlabelledTerm`), so none reaches an atom.
effectParamProblems l _ (EPIn other _ _) =
  ["label `\{effLabelName l}` takes no literal under another label, `\{other}`"]

-- The help for a set written where a label's elements are patterns: the elements
-- themselves, each as [spelled] writes it, together as [joined] writes them.  A set is
-- how a policy file and a Set label write several.
export
setOfPatternsHelp : Param ->
  EffParamTy ->
  (String -> String) ->
  (List String -> String) ->
  String
setOfPatternsHelp (PPrefix None | PPath None | PProgram None) (EPSet (elements@(_ :: _))) spelled joined =
  let lead = match elements
    [_] => "write the element alone"
    _ => "write one element each"
  "\{lead}: `\{joined (map (escStr >> spelled) elements)}`"
setOfPatternsHelp _ _ _ _ = ""

-- A written parameter as an element of [label]'s declared domain, or the
-- first problem that keeps it from being one (`effectParamMsg`'s wording).
-- Never the domain's top for a malformed parameter: a consumer reading an
-- allowance would otherwise widen it.
export
decodeWrittenParam : List (String, Param) ->
  EffLabel ->
  EffParamTy ->
  Result String Param
decodeWrittenParam domains label p =
  let top = dtopIn domains label
  match effectParamProblems label top p
    [] => Ok (writtenParam top p)
    m :: _ => Err (effectParamMsg "" label m)

-- An FFI parameter names a LIBRARY, not a host or path.  `<FFI "libcurl">`
-- read as a prefix is what the author meant, and `prefixConcrete` strips a
-- trailing `*`, so `dsub` cannot tell the two spellings apart.  FFI keeps its
-- own empty-string message, which names a library.
prefixLiteralProblems : String -> String -> List String
prefixLiteralProblems l pat =
  if l == "FFI" then
    if stringLength pat > 0 then
      []
    else
      ["the library pattern is empty; name the library, `<FFI \"curl\">`"]
  else if prefixPatternOk pat then
    []
  else
    [prefixPatternErrMsg "pattern"]

export
authorityAtomicLabelMsg : String -> EffLabel -> String
authorityAtomicLabelMsg here label =
  let name = effLabelName label
  let end =
    if standsForHostLabel label then
      hostNamesakeClause here label
    else
      "; declare it `effect \{name} Prefix`"
  "`Authority \{name}` needs a domain, but `\{name}` is an atomic label and declares none\{end}"

export
atomicLabelParamText : EffLabel -> String
atomicLabelParamText label =
  let name = effLabelName label
  let advice =
    if standsForHostLabel label then
      ""
    else
      "; declare it `effect \{name} Prefix` to parameterize it"
  "label `\{name}` is atomic and takes no parameter\{advice}"

-- A bare literal is checked as the first axis's value BEFORE it is lifted:
-- the lift canonicalises it, and an empty pattern canonicalises to the top.
primaryLiteralProblems : List (String, Param) -> String -> List String
primaryLiteralProblems ((name, PPrefix _) :: _) pat =
  if prefixPatternOk pat then [] else [prefixPatternErrMsg "\{name} pattern"]
primaryLiteralProblems _ _ = []

-- A written product's axes against the label's declared schema: every axis
-- must be declared, a Prefix axis takes a non-empty pattern or exact element, a Set
-- axis a set.
productAxesProblems : List (String, Param) -> Param -> List String
productAxesProblems schema (PProduct axes) =
  flatMap (a => axisProblems schema (fst a) (snd a)) axes
productAxesProblems _ _ = []

-- One element of a Product has one value on each axis; two values are two
-- elements, written as two.
repeatedAxisText : String -> String
repeatedAxisText name =
  "axis `\{name}` is written twice; write each value as its own element"

-- The names that occur more than once, each once, in first-occurrence order.
export
repeatedNames : List String -> List String -> List String
repeatedNames [] _ = []
repeatedNames (n :: rest) seen
  -- Bound: `seen` holds names repeated within the axes of one Product element.
  -- lint-disable-next-line rule-list-as-set
  | contains n seen = repeatedNames rest seen
  | contains n rest = n :: repeatedNames rest (n :: seen)
  | otherwise = repeatedNames rest seen

axisProblems : List (String, Param) -> String -> Param -> List String
axisProblems schema name p = match lookupAssoc name schema
  None => [
    "unknown product axis `\{name}`; declared axes: \{joinWith ", " (map fst schema)}",
  ]
  Some (PPrefix _) => match p
    PPrefix (Some pat) =>
      if prefixPatternOk pat then
        []
      else
        [prefixPatternErrMsg "\{name} pattern"]
    PPrefix None => []
    _ => ["axis `\{name}` takes a prefix pattern, not a set"]
  Some (PSet _) => match p
    PSet _ => []
    _ => ["axis `\{name}` takes a set, not a pattern"]
  Some _ => []

export
namesNoArgument : EffParamTy -> Bool
namesNoArgument (EPName _) = False
namesNoArgument (EPProduct axes) = not (axisNamesArgument axes)
namesNoArgument (p@(EPArg _ _ _ _)) = allList namesNoArgument (writtenTerms [p])
namesNoArgument (EPTop | EPLit _ | EPSet _ | EPIn _ _ _) = True

export
wrongShape : Param -> EffParamTy -> Bool
wrongShape (PProduct _) lit = isEPSet lit
wrongShape (PSet _) lit = isEPProduct lit
wrongShape _ lit = isEPSet lit || isEPProduct lit

-- What an element of the domain [top] is, with one written out.
export
shapeOf : Param -> String
shapeOf (PProduct _) = "axes; write them by name, as in `Host=\"example.com\"`"
shapeOf (PSet _) = "sets of names; write one such as `{\"GET\"}`"
shapeOf _ = "patterns; write one such as `\"example.com/*\"`"

-- The domain a qualifier's literals are read in: its names' or its labels'
-- (the first of [tops]), or without either the one the literals' shape gives.
export
qualifierDomainTop : List Param -> List EffParamTy -> Param
qualifierDomainTop (top :: _) _ = top
qualifierDomainTop [] lits = literalDomainTop lits

-- An unlabelled literal is text (EFFECTS-SEMANTICS §4.1), so it is no term
-- of a qualifier whose labels compare paths or program names.  Beside a
-- binder's name it is read in the binder's domain, and is not refused here.
export
unlabelledBeside : List Param -> Param -> List EffParamTy -> List String
unlabelledBeside (_ :: _) _ _ = []
unlabelledBeside [] top lits = match (
  filterMap labelOf lits,
  filterMap literalOf lits,
)
  (l :: _, s :: _) if orderKey top /= "" => [
    "the literal \{escStr s} has no label, so it compares text, and `\{l}` compares another way; write `\{l} \{escStr s}`",
  ]
  _ => []
  where
    labelOf p = match p
      EPIn l _ _ => Some l
      _ => None
    literalOf p = match p
      EPLit s => Some s
      _ => None

-- The domain a qualifier that names no binder is written in, read from its
-- literals' shape: a set is a Set domain's element, and anything else a
-- Prefix pattern (a string's own domain). Product axes have no schema to
-- read without a binder, so a Product literal needs one to name its label.
literalDomainTop : List EffParamTy -> Param
literalDomainTop lits = if allList isEPSet lits then PSet None else PPrefix None

isEPSet : EffParamTy -> Bool
isEPSet (EPSet _) = True
isEPSet _ = False

export
isEPProduct : EffParamTy -> Bool
isEPProduct (EPProduct _) = True
isEPProduct _ = False

-- Whether a term stands for an authority bound elsewhere, a name or an alias's
-- argument, and is no element written in place.
export
standsForAuthority : EffParamTy -> Bool
standsForAuthority (EPName _ | EPArg _ _ _ _) = True
standsForAuthority (EPTop | EPLit _ | EPSet _ | EPProduct _ | EPIn _ _ _) =
  False

-- A written product one of whose axes names an argument.
export
axisNamesArgument : List (String, EffParamTy) -> Bool
axisNamesArgument axes = anyList (a => standsForAuthority (snd a)) axes
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "TyConOrigin" true) (mem "writtenTerms" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "orderKey" false) (mem "subTopOf" false) (mem "productPrimaryLift" false) (mem "productOver" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "Atom" false) (mem "labelKey" false) (mem "builtinLabel" false) (mem "atomWith" false) (mem "effLabelName" false) (mem "effLabelOrigin" false) (mem "hostLabels" false) (mem "originPhraseIn" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "sortUniqS" false) (mem "filterList" false) (mem "contains" false) (mem "escStr" false) (mem "initList" false) (mem "joinWith" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false))))
(DTypeSig true "dtopIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "EffLabel") (TyCon "Param"))))
(DFunDef false "dtopIn" ((PVar "domains") (PVar "label")) (EApp (EVar "domainTop") (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "labelKey") (EVar "label"))) (EVar "domains"))))
(DTypeSig true "domainTop" (TyFun (TyApp (TyCon "Option") (TyCon "Param")) (TyCon "Param")))
(DFunDef false "domainTop" ((PCon "Some" (PCon "PPrefix" (PCon "None")))) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "domainTop" ((PCon "Some" (PCon "PPath" (PCon "None")))) (EApp (EVar "PPath") (EVar "None")))
(DFunDef false "domainTop" ((PCon "Some" (PCon "PProgram" (PCon "None")))) (EApp (EVar "PProgram") (EVar "None")))
(DFunDef false "domainTop" ((PCon "Some" (PCon "PSet" (PCon "None")))) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "domainTop" ((PCon "Some" (PAs "p" (PCon "PProduct" PWild)))) (EVar "p"))
(DFunDef false "domainTop" (PWild) (EVar "PUnit"))
(DTypeSig true "atomOfLabel" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "String") (TyCon "Atom"))))
(DFunDef false "atomOfLabel" ((PVar "domains") (PVar "l")) (EApp (EApp (EVar "atomWith") (EApp (EVar "builtinLabel") (EVar "l"))) (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EVar "builtinLabel") (EVar "l")))))
(DTypeSig true "writtenParam" (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyCon "Param"))))
(DFunDef false "writtenParam" ((PVar "top") (PCon "EPTop")) (EVar "top"))
(DFunDef false "writtenParam" ((PCon "PPrefix" (PCon "None")) (PCon "EPLit" (PVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "writtenParam" ((PCon "PPath" (PCon "None")) (PCon "EPLit" (PVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "writtenParam" ((PCon "PProgram" (PCon "None")) (PCon "EPLit" (PVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "writtenParam" ((PCon "PSet" (PCon "None")) (PCon "EPLit" (PVar "s"))) (EApp (EVar "PSet") (EApp (EVar "Some") (EListLit (EVar "s")))))
(DFunDef false "writtenParam" ((PCon "PSet" (PCon "None")) (PCon "EPSet" (PVar "xs"))) (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EVar "sortUniqS") (EVar "xs")))))
(DFunDef false "writtenParam" ((PCon "PProduct" (PVar "schema")) (PCon "EPLit" (PVar "s"))) (EApp (EApp (EVar "productPrimaryLift") (EVar "schema")) (EVar "s")))
(DFunDef false "writtenParam" ((PCon "PProduct" (PVar "schema")) (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "productOver") (EVar "schema")) (EApp (EApp (EVar "map") (EVar "writtenAxis")) (EVar "axes"))))
(DFunDef false "writtenParam" ((PVar "top") PWild) (EVar "top"))
(DTypeSig false "checkedAxis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyCon "EffParamTy")) (TyTuple (TyCon "String") (TyCon "Param")))))
(DFunDef false "checkedAxis" ((PVar "schema") (PTuple (PVar "name") (PVar "term"))) (EIf (EApp (EVar "standsForAuthority") (EVar "term")) (ETuple (EVar "name") (EApp (EApp (EApp (EVar "option") (EVar "PUnit")) (EVar "subTopOf")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "schema")))) (EApp (EVar "writtenAxis") (ETuple (EVar "name") (EVar "term")))))
(DTypeSig true "writtenAxis" (TyFun (TyTuple (TyCon "String") (TyCon "EffParamTy")) (TyTuple (TyCon "String") (TyCon "Param"))))
(DFunDef false "writtenAxis" ((PTuple (PVar "name") (PCon "EPLit" (PVar "s")))) (ETuple (EVar "name") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "writtenAxis" ((PTuple (PVar "name") (PCon "EPSet" (PVar "xs")))) (ETuple (EVar "name") (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EVar "sortUniqS") (EVar "xs"))))))
(DFunDef false "writtenAxis" ((PTuple (PVar "name") PWild)) (ETuple (EVar "name") (EVar "PUnit")))
(DTypeSig false "prefixPatternOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "prefixPatternOk" ((PVar "s")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))))
(DTypeSig true "wildcardProblems" (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wildcardProblems" ((POr (PCon "PPrefix" (PCon "None")) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None"))) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "wildcardProblem") (ELit (LString ""))) (EVar "pat")))
(DFunDef false "wildcardProblems" ((PCon "PProduct" (PCons (PTuple (PVar "name") (PCon "PPrefix" PWild)) PWild)) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "wildcardProblem") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EVar "pat")))
(DFunDef false "wildcardProblems" ((PCon "PProduct" PWild) (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "name") (PVar "value"))) (EMatch (EVar "value") (arm (PCon "EPLit" (PVar "pat")) () (EApp (EApp (EVar "wildcardProblem") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EVar "pat"))) (arm PWild () (EListLit))))) (EVar "axes")))
(DFunDef false "wildcardProblems" (PWild PWild) (EListLit))
(DTypeSig false "wildcardProblem" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wildcardProblem" ((PVar "axis") (PVar "pat")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "*"))) (EVar "pat")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "<" (EVar "at") (EBinOp "-" (EApp (EVar "stringLength") (EVar "pat")) (ELit (LInt 1)))))) (EBlock (DoLet false false (PVar "begins") (EApp (EVar "escStr") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "pat")) (ELit (LString "*"))))) (DoLet false false (PVar "whole") (EIf (EBinOp "==" (EVar "at") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "every ")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "element"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "every ")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "element that begins with "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "pat"))))) (ELit (LString ""))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "element "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "pat")))) (ELit (LString " has a `*` before its last character, where it matches nothing but itself; write "))) (EApp (EVar "$core.display") (EVar "begins"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString ", or write out each exact element, such as "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EApp (EVar "exampleOf") (EVar "pat"))))) (ELit (LString ""))))))) (arm PWild () (EListLit))))
(DTypeSig false "exampleOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "exampleOf" ((PVar "pat")) (EApp (EApp (EVar "joinWith") (ELit (LString "x"))) (EApp (EVar "starless") (EApp (EApp (EVar "split") (ELit (LString "*"))) (EVar "pat")))))
(DTypeSig false "starless" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "starless" ((PCons (PVar "first") (PVar "rest"))) (EBinOp "::" (EVar "first") (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "initList") (EVar "rest"))) (EApp (EVar "lastPart") (EVar "rest")))))
(DFunDef false "starless" ((PList)) (EListLit))
(DTypeSig false "lastPart" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lastPart" ((PList)) (EListLit))
(DFunDef false "lastPart" ((PList (PVar "part"))) (EListLit (EVar "part")))
(DFunDef false "lastPart" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastPart") (EVar "rest")))
(DTypeSig true "effectParamFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "effectParamFault" ((PVar "name") (PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "invalid effect parameter on <")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ">: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))
(DTypeSig true "effectParamMsg" (TyFun (TyCon "String") (TyFun (TyCon "EffLabel") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "effectParamMsg" ((PVar "here") (PVar "label") (PVar "why")) (EBinOp "++" (EApp (EApp (EVar "effectParamFault") (EApp (EVar "effLabelName") (EVar "label"))) (EVar "why")) (EApp (EApp (EVar "hostNamesakeClause") (EVar "here")) (EVar "label"))))
(DTypeSig true "hostNamesakeClause" (TyFun (TyCon "String") (TyFun (TyCon "EffLabel") (TyCon "String"))))
(DFunDef false "hostNamesakeClause" ((PVar "here") (PVar "label")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "effLabelName") (EVar "label"))) (DoExpr (EIf (EApp (EVar "standsForHostLabel") (EVar "label")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; this `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` comes from "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "originPhraseIn") (EVar "here")) (EApp (EVar "effLabelOrigin") (EVar "label"))))) (ELit (LString " and is not the language's own `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))) (ELit (LString ""))))))
(DTypeSig true "standsForHostLabel" (TyFun (TyCon "EffLabel") (TyCon "Bool")))
(DFunDef false "standsForHostLabel" ((PCon "EffLabel" (PVar "name") (PCon "OriginModule" PWild))) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "FFI"))) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "hostLabels"))))
(DFunDef false "standsForHostLabel" (PWild) (EVar "False"))
(DTypeSig false "prefixPatternErrMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "prefixPatternErrMsg" ((PVar "noun")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " is empty; name the element, or write the bare label for the whole domain"))))
(DTypeSig true "effectParamProblems" (TyFun (TyCon "EffLabel") (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PUnit") (PCon "EPName" PWild)) (EListLit (EApp (EVar "atomicLabelParamText") (EVar "l"))))
(DFunDef false "effectParamProblems" (PWild PWild (PCon "EPName" PWild)) (EListLit))
(DFunDef false "effectParamProblems" (PWild PWild (PCon "EPTop")) (EListLit))
(DFunDef false "effectParamProblems" (PWild PWild (PCon "EPArg" PWild PWild PWild PWild)) (EListLit))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PPrefix" (PCon "None")) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "prefixLiteralProblems") (EApp (EVar "effLabelName") (EVar "l"))) (EVar "pat")))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PPath" (PCon "None")) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "prefixLiteralProblems") (EApp (EVar "effLabelName") (EVar "l"))) (EVar "pat")))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PProgram" (PCon "None")) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "prefixLiteralProblems") (EApp (EVar "effLabelName") (EVar "l"))) (EVar "pat")))
(DFunDef false "effectParamProblems" (PWild (PCon "PSet" (PCon "None")) (PCon "EPLit" PWild)) (EListLit))
(DFunDef false "effectParamProblems" ((PVar "_l") (PCon "PProduct" (PVar "schema")) (PCon "EPLit" (PVar "pat"))) (EBinOp "++" (EApp (EApp (EVar "primaryLiteralProblems") (EVar "schema")) (EVar "pat")) (EApp (EApp (EVar "productAxesProblems") (EVar "schema")) (EApp (EApp (EVar "productPrimaryLift") (EVar "schema")) (EVar "pat")))))
(DFunDef false "effectParamProblems" ((PVar "l") PWild (PCon "EPLit" PWild)) (EListLit (EApp (EVar "atomicLabelParamText") (EVar "l"))))
(DFunDef false "effectParamProblems" (PWild (PCon "PSet" (PCon "None")) (PCon "EPSet" PWild)) (EListLit))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PPrefix" (PCon "None")) (PCon "EPSet" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes a prefix pattern, not a set")))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PPath" (PCon "None")) (PCon "EPSet" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes a prefix pattern, not a set")))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PProgram" (PCon "None")) (PCon "EPSet" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes a prefix pattern, not a set")))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PProduct" PWild) (PCon "EPSet" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes named axes such as `Host=... Method=...`, not a bare set")))))
(DFunDef false "effectParamProblems" ((PVar "l") PWild (PCon "EPSet" PWild)) (EListLit (EApp (EVar "atomicLabelParamText") (EVar "l"))))
(DFunDef false "effectParamProblems" (PWild (PCon "PProduct" (PVar "schema")) (PCon "EPProduct" (PVar "axes"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "repeatedAxisText")) (EApp (EApp (EVar "repeatedNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "axes"))) (EListLit))) (EApp (EApp (EVar "productAxesProblems") (EVar "schema")) (EApp (EVar "PProduct") (EApp (EApp (EVar "map") (EApp (EVar "checkedAxis") (EVar "schema"))) (EVar "axes"))))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PUnit") (PCon "EPProduct" PWild)) (EListLit (EApp (EVar "atomicLabelParamText") (EVar "l"))))
(DFunDef false "effectParamProblems" ((PVar "l") PWild (PCon "EPProduct" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` is not a product domain and takes no axes")))))
(DFunDef false "effectParamProblems" ((PVar "l") PWild (PCon "EPIn" (PVar "other") PWild PWild)) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes no literal under another label, `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`")))))
(DTypeSig true "setOfPatternsHelp" (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")) (TyCon "String"))))))
(DFunDef false "setOfPatternsHelp" ((POr (PCon "PPrefix" (PCon "None")) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None"))) (PCon "EPSet" (PAs "elements" (PCons PWild PWild))) (PVar "spelled") (PVar "joined")) (EBlock (DoLet false false (PVar "lead") (EMatch (EVar "elements") (arm (PList PWild) () (ELit (LString "write the element alone"))) (arm PWild () (ELit (LString "write one element each"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EApp (EVar "joined") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "escStr") (EVar "spelled"))) (EVar "elements"))))) (ELit (LString "`"))))))
(DFunDef false "setOfPatternsHelp" (PWild PWild PWild PWild) (ELit (LString "")))
(DTypeSig true "decodeWrittenParam" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "EffLabel") (TyFun (TyCon "EffParamTy") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Param"))))))
(DFunDef false "decodeWrittenParam" ((PVar "domains") (PVar "label") (PVar "p")) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EVar "label"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "effectParamProblems") (EVar "label")) (EVar "top")) (EVar "p")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EVar "p")))) (arm (PCons (PVar "m") PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "effectParamMsg") (ELit (LString ""))) (EVar "label")) (EVar "m"))))))))
(DTypeSig false "prefixLiteralProblems" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "prefixLiteralProblems" ((PVar "l") (PVar "pat")) (EIf (EBinOp "==" (EVar "l") (ELit (LString "FFI"))) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "pat")) (ELit (LInt 0))) (EListLit) (EListLit (ELit (LString "the library pattern is empty; name the library, `<FFI \"curl\">`")))) (EIf (EApp (EVar "prefixPatternOk") (EVar "pat")) (EListLit) (EListLit (EApp (EVar "prefixPatternErrMsg") (ELit (LString "pattern")))))))
(DTypeSig true "authorityAtomicLabelMsg" (TyFun (TyCon "String") (TyFun (TyCon "EffLabel") (TyCon "String"))))
(DFunDef false "authorityAtomicLabelMsg" ((PVar "here") (PVar "label")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "effLabelName") (EVar "label"))) (DoLet false false (PVar "end") (EIf (EApp (EVar "standsForHostLabel") (EVar "label")) (EApp (EApp (EVar "hostNamesakeClause") (EVar "here")) (EVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "; declare it `effect ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " Prefix`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Authority ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` needs a domain, but `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is an atomic label and declares none"))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString ""))))))
(DTypeSig true "atomicLabelParamText" (TyFun (TyCon "EffLabel") (TyCon "String")))
(DFunDef false "atomicLabelParamText" ((PVar "label")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "effLabelName") (EVar "label"))) (DoLet false false (PVar "advice") (EIf (EApp (EVar "standsForHostLabel") (EVar "label")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "; declare it `effect ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " Prefix` to parameterize it"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is atomic and takes no parameter"))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))
(DTypeSig false "primaryLiteralProblems" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "primaryLiteralProblems" ((PCons (PTuple (PVar "name") (PCon "PPrefix" PWild)) PWild) (PVar "pat")) (EIf (EApp (EVar "prefixPatternOk") (EVar "pat")) (EListLit) (EListLit (EApp (EVar "prefixPatternErrMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " pattern")))))))
(DFunDef false "primaryLiteralProblems" (PWild PWild) (EListLit))
(DTypeSig false "productAxesProblems" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "productAxesProblems" ((PVar "schema") (PCon "PProduct" (PVar "axes"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EVar "axisProblems") (EVar "schema")) (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "snd") (EVar "a"))))) (EVar "axes")))
(DFunDef false "productAxesProblems" (PWild PWild) (EListLit))
(DTypeSig false "repeatedAxisText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repeatedAxisText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is written twice; write each value as its own element"))))
(DTypeSig true "repeatedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "repeatedNames" ((PList) PWild) (EListLit))
(DFunDef false "repeatedNames" ((PCons (PVar "n") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "seen")) (EApp (EApp (EVar "repeatedNames") (EVar "rest")) (EVar "seen")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "rest")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "repeatedNames") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "seen")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "repeatedNames") (EVar "rest")) (EVar "seen")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "axisProblems" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "axisProblems" ((PVar "schema") (PVar "name") (PVar "p")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "schema")) (arm (PCon "None") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown product axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; declared axes: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "schema"))))) (ELit (LString ""))))) (arm (PCon "Some" (PCon "PPrefix" PWild)) () (EMatch (EVar "p") (arm (PCon "PPrefix" (PCon "Some" (PVar "pat"))) () (EIf (EApp (EVar "prefixPatternOk") (EVar "pat")) (EListLit) (EListLit (EApp (EVar "prefixPatternErrMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " pattern"))))))) (arm (PCon "PPrefix" (PCon "None")) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes a prefix pattern, not a set"))))))) (arm (PCon "Some" (PCon "PSet" PWild)) () (EMatch (EVar "p") (arm (PCon "PSet" PWild) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes a set, not a pattern"))))))) (arm (PCon "Some" PWild) () (EListLit))))
(DTypeSig true "namesNoArgument" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "namesNoArgument" ((PCon "EPName" PWild)) (EVar "False"))
(DFunDef false "namesNoArgument" ((PCon "EPProduct" (PVar "axes"))) (EApp (EVar "not") (EApp (EVar "axisNamesArgument") (EVar "axes"))))
(DFunDef false "namesNoArgument" ((PAs "p" (PCon "EPArg" PWild PWild PWild PWild))) (EApp (EApp (EVar "allList") (EVar "namesNoArgument")) (EApp (EVar "writtenTerms") (EListLit (EVar "p")))))
(DFunDef false "namesNoArgument" ((POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EVar "True"))
(DTypeSig true "wrongShape" (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyCon "Bool"))))
(DFunDef false "wrongShape" ((PCon "PProduct" PWild) (PVar "lit")) (EApp (EVar "isEPSet") (EVar "lit")))
(DFunDef false "wrongShape" ((PCon "PSet" PWild) (PVar "lit")) (EApp (EVar "isEPProduct") (EVar "lit")))
(DFunDef false "wrongShape" (PWild (PVar "lit")) (EBinOp "||" (EApp (EVar "isEPSet") (EVar "lit")) (EApp (EVar "isEPProduct") (EVar "lit"))))
(DTypeSig true "shapeOf" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "shapeOf" ((PCon "PProduct" PWild)) (ELit (LString "axes; write them by name, as in `Host=\"example.com\"`")))
(DFunDef false "shapeOf" ((PCon "PSet" PWild)) (ELit (LString "sets of names; write one such as `{\"GET\"}`")))
(DFunDef false "shapeOf" (PWild) (ELit (LString "patterns; write one such as `\"example.com/*\"`")))
(DTypeSig true "qualifierDomainTop" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "Param"))))
(DFunDef false "qualifierDomainTop" ((PCons (PVar "top") PWild) PWild) (EVar "top"))
(DFunDef false "qualifierDomainTop" ((PList) (PVar "lits")) (EApp (EVar "literalDomainTop") (EVar "lits")))
(DTypeSig true "unlabelledBeside" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unlabelledBeside" ((PCons PWild PWild) PWild PWild) (EListLit))
(DFunDef false "unlabelledBeside" ((PList) (PVar "top") (PVar "lits")) (ELetGroup ((lgb "labelOf" (clause ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPIn" (PVar "l") PWild PWild) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None"))))) (lgb "literalOf" (clause ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPLit" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm PWild () (EVar "None")))))) (EMatch (ETuple (EApp (EApp (EVar "filterMap") (EVar "labelOf")) (EVar "lits")) (EApp (EApp (EVar "filterMap") (EVar "literalOf")) (EVar "lits"))) (arm (PTuple (PCons (PVar "l") PWild) (PCons (PVar "s") PWild)) ((GBool (EBinOp "/=" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString ""))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the literal ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "s")))) (ELit (LString " has no label, so it compares text, and `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` compares another way; write `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "s")))) (ELit (LString "`"))))) (arm PWild () (EListLit)))))
(DTypeSig false "literalDomainTop" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "Param")))
(DFunDef false "literalDomainTop" ((PVar "lits")) (EIf (EApp (EApp (EVar "allList") (EVar "isEPSet")) (EVar "lits")) (EApp (EVar "PSet") (EVar "None")) (EApp (EVar "PPrefix") (EVar "None"))))
(DTypeSig false "isEPSet" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isEPSet" ((PCon "EPSet" PWild)) (EVar "True"))
(DFunDef false "isEPSet" (PWild) (EVar "False"))
(DTypeSig true "isEPProduct" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isEPProduct" ((PCon "EPProduct" PWild)) (EVar "True"))
(DFunDef false "isEPProduct" (PWild) (EVar "False"))
(DTypeSig true "standsForAuthority" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "standsForAuthority" ((POr (PCon "EPName" PWild) (PCon "EPArg" PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "standsForAuthority" ((POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPProduct" PWild) (PCon "EPIn" PWild PWild PWild))) (EVar "False"))
(DTypeSig true "axisNamesArgument" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyCon "Bool")))
(DFunDef false "axisNamesArgument" ((PVar "axes")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "standsForAuthority") (EApp (EVar "snd") (EVar "a"))))) (EVar "axes")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "TyConOrigin" true) (mem "writtenTerms" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "orderKey" false) (mem "subTopOf" false) (mem "productPrimaryLift" false) (mem "productOver" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "Atom" false) (mem "labelKey" false) (mem "builtinLabel" false) (mem "atomWith" false) (mem "effLabelName" false) (mem "effLabelOrigin" false) (mem "hostLabels" false) (mem "originPhraseIn" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "sortUniqS" false) (mem "filterList" false) (mem "contains" false) (mem "escStr" false) (mem "initList" false) (mem "joinWith" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false))))
(DTypeSig true "dtopIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "EffLabel") (TyCon "Param"))))
(DFunDef false "dtopIn" ((PVar "domains") (PVar "label")) (EApp (EVar "domainTop") (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "labelKey") (EVar "label"))) (EVar "domains"))))
(DTypeSig true "domainTop" (TyFun (TyApp (TyCon "Option") (TyCon "Param")) (TyCon "Param")))
(DFunDef false "domainTop" ((PCon "Some" (PCon "PPrefix" (PCon "None")))) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "domainTop" ((PCon "Some" (PCon "PPath" (PCon "None")))) (EApp (EVar "PPath") (EVar "None")))
(DFunDef false "domainTop" ((PCon "Some" (PCon "PProgram" (PCon "None")))) (EApp (EVar "PProgram") (EVar "None")))
(DFunDef false "domainTop" ((PCon "Some" (PCon "PSet" (PCon "None")))) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "domainTop" ((PCon "Some" (PAs "p" (PCon "PProduct" PWild)))) (EVar "p"))
(DFunDef false "domainTop" (PWild) (EVar "PUnit"))
(DTypeSig true "atomOfLabel" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "String") (TyCon "Atom"))))
(DFunDef false "atomOfLabel" ((PVar "domains") (PVar "l")) (EApp (EApp (EVar "atomWith") (EApp (EVar "builtinLabel") (EVar "l"))) (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EVar "builtinLabel") (EVar "l")))))
(DTypeSig true "writtenParam" (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyCon "Param"))))
(DFunDef false "writtenParam" ((PVar "top") (PCon "EPTop")) (EVar "top"))
(DFunDef false "writtenParam" ((PCon "PPrefix" (PCon "None")) (PCon "EPLit" (PVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "writtenParam" ((PCon "PPath" (PCon "None")) (PCon "EPLit" (PVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "writtenParam" ((PCon "PProgram" (PCon "None")) (PCon "EPLit" (PVar "s"))) (EApp (EVar "canonParam") (EApp (EVar "PProgram") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "writtenParam" ((PCon "PSet" (PCon "None")) (PCon "EPLit" (PVar "s"))) (EApp (EVar "PSet") (EApp (EVar "Some") (EListLit (EVar "s")))))
(DFunDef false "writtenParam" ((PCon "PSet" (PCon "None")) (PCon "EPSet" (PVar "xs"))) (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EVar "sortUniqS") (EVar "xs")))))
(DFunDef false "writtenParam" ((PCon "PProduct" (PVar "schema")) (PCon "EPLit" (PVar "s"))) (EApp (EApp (EVar "productPrimaryLift") (EVar "schema")) (EVar "s")))
(DFunDef false "writtenParam" ((PCon "PProduct" (PVar "schema")) (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "productOver") (EVar "schema")) (EApp (EApp (EMethodRef "map") (EVar "writtenAxis")) (EVar "axes"))))
(DFunDef false "writtenParam" ((PVar "top") PWild) (EVar "top"))
(DTypeSig false "checkedAxis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyCon "EffParamTy")) (TyTuple (TyCon "String") (TyCon "Param")))))
(DFunDef false "checkedAxis" ((PVar "schema") (PTuple (PVar "name") (PVar "term"))) (EIf (EApp (EVar "standsForAuthority") (EVar "term")) (ETuple (EVar "name") (EApp (EApp (EApp (EVar "option") (EVar "PUnit")) (EVar "subTopOf")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "schema")))) (EApp (EVar "writtenAxis") (ETuple (EVar "name") (EVar "term")))))
(DTypeSig true "writtenAxis" (TyFun (TyTuple (TyCon "String") (TyCon "EffParamTy")) (TyTuple (TyCon "String") (TyCon "Param"))))
(DFunDef false "writtenAxis" ((PTuple (PVar "name") (PCon "EPLit" (PVar "s")))) (ETuple (EVar "name") (EApp (EVar "PPrefix") (EApp (EVar "Some") (EVar "s")))))
(DFunDef false "writtenAxis" ((PTuple (PVar "name") (PCon "EPSet" (PVar "xs")))) (ETuple (EVar "name") (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EVar "sortUniqS") (EVar "xs"))))))
(DFunDef false "writtenAxis" ((PTuple (PVar "name") PWild)) (ETuple (EVar "name") (EVar "PUnit")))
(DTypeSig false "prefixPatternOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "prefixPatternOk" ((PVar "s")) (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))))
(DTypeSig true "wildcardProblems" (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wildcardProblems" ((POr (PCon "PPrefix" (PCon "None")) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None"))) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "wildcardProblem") (ELit (LString ""))) (EVar "pat")))
(DFunDef false "wildcardProblems" ((PCon "PProduct" (PCons (PTuple (PVar "name") (PCon "PPrefix" PWild)) PWild)) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "wildcardProblem") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EVar "pat")))
(DFunDef false "wildcardProblems" ((PCon "PProduct" PWild) (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "name") (PVar "value"))) (EMatch (EVar "value") (arm (PCon "EPLit" (PVar "pat")) () (EApp (EApp (EVar "wildcardProblem") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ")))) (EVar "pat"))) (arm PWild () (EListLit))))) (EVar "axes")))
(DFunDef false "wildcardProblems" (PWild PWild) (EListLit))
(DTypeSig false "wildcardProblem" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wildcardProblem" ((PVar "axis") (PVar "pat")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "*"))) (EVar "pat")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "<" (EVar "at") (EBinOp "-" (EApp (EVar "stringLength") (EVar "pat")) (ELit (LInt 1)))))) (EBlock (DoLet false false (PVar "begins") (EApp (EVar "escStr") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "pat")) (ELit (LString "*"))))) (DoLet false false (PVar "whole") (EIf (EBinOp "==" (EVar "at") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "every ")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "element"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "every ")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "element that begins with "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "pat"))))) (ELit (LString ""))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "element "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "pat")))) (ELit (LString " has a `*` before its last character, where it matches nothing but itself; write "))) (EApp (EVar "$core.display") (EVar "begins"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString ", or write out each exact element, such as "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EApp (EVar "exampleOf") (EVar "pat"))))) (ELit (LString ""))))))) (arm PWild () (EListLit))))
(DTypeSig false "exampleOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "exampleOf" ((PVar "pat")) (EApp (EApp (EVar "joinWith") (ELit (LString "x"))) (EApp (EVar "starless") (EApp (EApp (EVar "split") (ELit (LString "*"))) (EVar "pat")))))
(DTypeSig false "starless" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "starless" ((PCons (PVar "first") (PVar "rest"))) (EBinOp "::" (EVar "first") (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "initList") (EVar "rest"))) (EApp (EVar "lastPart") (EVar "rest")))))
(DFunDef false "starless" ((PList)) (EListLit))
(DTypeSig false "lastPart" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lastPart" ((PList)) (EListLit))
(DFunDef false "lastPart" ((PList (PVar "part"))) (EListLit (EVar "part")))
(DFunDef false "lastPart" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastPart") (EVar "rest")))
(DTypeSig true "effectParamFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "effectParamFault" ((PVar "name") (PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "invalid effect parameter on <")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ">: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))
(DTypeSig true "effectParamMsg" (TyFun (TyCon "String") (TyFun (TyCon "EffLabel") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "effectParamMsg" ((PVar "here") (PVar "label") (PVar "why")) (EBinOp "++" (EApp (EApp (EVar "effectParamFault") (EApp (EVar "effLabelName") (EVar "label"))) (EVar "why")) (EApp (EApp (EVar "hostNamesakeClause") (EVar "here")) (EVar "label"))))
(DTypeSig true "hostNamesakeClause" (TyFun (TyCon "String") (TyFun (TyCon "EffLabel") (TyCon "String"))))
(DFunDef false "hostNamesakeClause" ((PVar "here") (PVar "label")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "effLabelName") (EVar "label"))) (DoExpr (EIf (EApp (EVar "standsForHostLabel") (EVar "label")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; this `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` comes from "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "originPhraseIn") (EVar "here")) (EApp (EVar "effLabelOrigin") (EVar "label"))))) (ELit (LString " and is not the language's own `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))) (ELit (LString ""))))))
(DTypeSig true "standsForHostLabel" (TyFun (TyCon "EffLabel") (TyCon "Bool")))
(DFunDef false "standsForHostLabel" ((PCon "EffLabel" (PVar "name") (PCon "OriginModule" PWild))) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "FFI"))) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "hostLabels"))))
(DFunDef false "standsForHostLabel" (PWild) (EVar "False"))
(DTypeSig false "prefixPatternErrMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "prefixPatternErrMsg" ((PVar "noun")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " is empty; name the element, or write the bare label for the whole domain"))))
(DTypeSig true "effectParamProblems" (TyFun (TyCon "EffLabel") (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PUnit") (PCon "EPName" PWild)) (EListLit (EApp (EVar "atomicLabelParamText") (EVar "l"))))
(DFunDef false "effectParamProblems" (PWild PWild (PCon "EPName" PWild)) (EListLit))
(DFunDef false "effectParamProblems" (PWild PWild (PCon "EPTop")) (EListLit))
(DFunDef false "effectParamProblems" (PWild PWild (PCon "EPArg" PWild PWild PWild PWild)) (EListLit))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PPrefix" (PCon "None")) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "prefixLiteralProblems") (EApp (EVar "effLabelName") (EVar "l"))) (EVar "pat")))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PPath" (PCon "None")) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "prefixLiteralProblems") (EApp (EVar "effLabelName") (EVar "l"))) (EVar "pat")))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PProgram" (PCon "None")) (PCon "EPLit" (PVar "pat"))) (EApp (EApp (EVar "prefixLiteralProblems") (EApp (EVar "effLabelName") (EVar "l"))) (EVar "pat")))
(DFunDef false "effectParamProblems" (PWild (PCon "PSet" (PCon "None")) (PCon "EPLit" PWild)) (EListLit))
(DFunDef false "effectParamProblems" ((PVar "_l") (PCon "PProduct" (PVar "schema")) (PCon "EPLit" (PVar "pat"))) (EBinOp "++" (EApp (EApp (EVar "primaryLiteralProblems") (EVar "schema")) (EVar "pat")) (EApp (EApp (EVar "productAxesProblems") (EVar "schema")) (EApp (EApp (EVar "productPrimaryLift") (EVar "schema")) (EVar "pat")))))
(DFunDef false "effectParamProblems" ((PVar "l") PWild (PCon "EPLit" PWild)) (EListLit (EApp (EVar "atomicLabelParamText") (EVar "l"))))
(DFunDef false "effectParamProblems" (PWild (PCon "PSet" (PCon "None")) (PCon "EPSet" PWild)) (EListLit))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PPrefix" (PCon "None")) (PCon "EPSet" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes a prefix pattern, not a set")))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PPath" (PCon "None")) (PCon "EPSet" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes a prefix pattern, not a set")))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PProgram" (PCon "None")) (PCon "EPSet" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes a prefix pattern, not a set")))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PProduct" PWild) (PCon "EPSet" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes named axes such as `Host=... Method=...`, not a bare set")))))
(DFunDef false "effectParamProblems" ((PVar "l") PWild (PCon "EPSet" PWild)) (EListLit (EApp (EVar "atomicLabelParamText") (EVar "l"))))
(DFunDef false "effectParamProblems" (PWild (PCon "PProduct" (PVar "schema")) (PCon "EPProduct" (PVar "axes"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "repeatedAxisText")) (EApp (EApp (EVar "repeatedNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "axes"))) (EListLit))) (EApp (EApp (EVar "productAxesProblems") (EVar "schema")) (EApp (EVar "PProduct") (EApp (EApp (EMethodRef "map") (EApp (EVar "checkedAxis") (EVar "schema"))) (EVar "axes"))))))
(DFunDef false "effectParamProblems" ((PVar "l") (PCon "PUnit") (PCon "EPProduct" PWild)) (EListLit (EApp (EVar "atomicLabelParamText") (EVar "l"))))
(DFunDef false "effectParamProblems" ((PVar "l") PWild (PCon "EPProduct" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` is not a product domain and takes no axes")))))
(DFunDef false "effectParamProblems" ((PVar "l") PWild (PCon "EPIn" (PVar "other") PWild PWild)) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString "` takes no literal under another label, `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`")))))
(DTypeSig true "setOfPatternsHelp" (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")) (TyCon "String"))))))
(DFunDef false "setOfPatternsHelp" ((POr (PCon "PPrefix" (PCon "None")) (PCon "PPath" (PCon "None")) (PCon "PProgram" (PCon "None"))) (PCon "EPSet" (PAs "elements" (PCons PWild PWild))) (PVar "spelled") (PVar "joined")) (EBlock (DoLet false false (PVar "lead") (EMatch (EVar "elements") (arm (PList PWild) () (ELit (LString "write the element alone"))) (arm PWild () (ELit (LString "write one element each"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EApp (EVar "joined") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "escStr") (EVar "spelled"))) (EVar "elements"))))) (ELit (LString "`"))))))
(DFunDef false "setOfPatternsHelp" (PWild PWild PWild PWild) (ELit (LString "")))
(DTypeSig true "decodeWrittenParam" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "EffLabel") (TyFun (TyCon "EffParamTy") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Param"))))))
(DFunDef false "decodeWrittenParam" ((PVar "domains") (PVar "label") (PVar "p")) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EVar "label"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "effectParamProblems") (EVar "label")) (EVar "top")) (EVar "p")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EVar "p")))) (arm (PCons (PVar "m") PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "effectParamMsg") (ELit (LString ""))) (EVar "label")) (EVar "m"))))))))
(DTypeSig false "prefixLiteralProblems" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "prefixLiteralProblems" ((PVar "l") (PVar "pat")) (EIf (EBinOp "==" (EVar "l") (ELit (LString "FFI"))) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "pat")) (ELit (LInt 0))) (EListLit) (EListLit (ELit (LString "the library pattern is empty; name the library, `<FFI \"curl\">`")))) (EIf (EApp (EVar "prefixPatternOk") (EVar "pat")) (EListLit) (EListLit (EApp (EVar "prefixPatternErrMsg") (ELit (LString "pattern")))))))
(DTypeSig true "authorityAtomicLabelMsg" (TyFun (TyCon "String") (TyFun (TyCon "EffLabel") (TyCon "String"))))
(DFunDef false "authorityAtomicLabelMsg" ((PVar "here") (PVar "label")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "effLabelName") (EVar "label"))) (DoLet false false (PVar "end") (EIf (EApp (EVar "standsForHostLabel") (EVar "label")) (EApp (EApp (EVar "hostNamesakeClause") (EVar "here")) (EVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "; declare it `effect ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " Prefix`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Authority ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` needs a domain, but `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is an atomic label and declares none"))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString ""))))))
(DTypeSig true "atomicLabelParamText" (TyFun (TyCon "EffLabel") (TyCon "String")))
(DFunDef false "atomicLabelParamText" ((PVar "label")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "effLabelName") (EVar "label"))) (DoLet false false (PVar "advice") (EIf (EApp (EVar "standsForHostLabel") (EVar "label")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "; declare it `effect ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " Prefix` to parameterize it"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "label `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is atomic and takes no parameter"))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))
(DTypeSig false "primaryLiteralProblems" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "primaryLiteralProblems" ((PCons (PTuple (PVar "name") (PCon "PPrefix" PWild)) PWild) (PVar "pat")) (EIf (EApp (EVar "prefixPatternOk") (EVar "pat")) (EListLit) (EListLit (EApp (EVar "prefixPatternErrMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " pattern")))))))
(DFunDef false "primaryLiteralProblems" (PWild PWild) (EListLit))
(DTypeSig false "productAxesProblems" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "productAxesProblems" ((PVar "schema") (PCon "PProduct" (PVar "axes"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EVar "axisProblems") (EVar "schema")) (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "snd") (EVar "a"))))) (EVar "axes")))
(DFunDef false "productAxesProblems" (PWild PWild) (EListLit))
(DTypeSig false "repeatedAxisText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repeatedAxisText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is written twice; write each value as its own element"))))
(DTypeSig true "repeatedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "repeatedNames" ((PList) PWild) (EListLit))
(DFunDef false "repeatedNames" ((PCons (PVar "n") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "seen")) (EApp (EApp (EVar "repeatedNames") (EVar "rest")) (EVar "seen")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "rest")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "repeatedNames") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "seen")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "repeatedNames") (EVar "rest")) (EVar "seen")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "axisProblems" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "axisProblems" ((PVar "schema") (PVar "name") (PVar "p")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "schema")) (arm (PCon "None") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown product axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; declared axes: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "schema"))))) (ELit (LString ""))))) (arm (PCon "Some" (PCon "PPrefix" PWild)) () (EMatch (EVar "p") (arm (PCon "PPrefix" (PCon "Some" (PVar "pat"))) () (EIf (EApp (EVar "prefixPatternOk") (EVar "pat")) (EListLit) (EListLit (EApp (EVar "prefixPatternErrMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " pattern"))))))) (arm (PCon "PPrefix" (PCon "None")) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes a prefix pattern, not a set"))))))) (arm (PCon "Some" (PCon "PSet" PWild)) () (EMatch (EVar "p") (arm (PCon "PSet" PWild) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes a set, not a pattern"))))))) (arm (PCon "Some" PWild) () (EListLit))))
(DTypeSig true "namesNoArgument" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "namesNoArgument" ((PCon "EPName" PWild)) (EVar "False"))
(DFunDef false "namesNoArgument" ((PCon "EPProduct" (PVar "axes"))) (EApp (EVar "not") (EApp (EVar "axisNamesArgument") (EVar "axes"))))
(DFunDef false "namesNoArgument" ((PAs "p" (PCon "EPArg" PWild PWild PWild PWild))) (EApp (EApp (EVar "allList") (EVar "namesNoArgument")) (EApp (EVar "writtenTerms") (EListLit (EVar "p")))))
(DFunDef false "namesNoArgument" ((POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EVar "True"))
(DTypeSig true "wrongShape" (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyCon "Bool"))))
(DFunDef false "wrongShape" ((PCon "PProduct" PWild) (PVar "lit")) (EApp (EVar "isEPSet") (EVar "lit")))
(DFunDef false "wrongShape" ((PCon "PSet" PWild) (PVar "lit")) (EApp (EVar "isEPProduct") (EVar "lit")))
(DFunDef false "wrongShape" (PWild (PVar "lit")) (EBinOp "||" (EApp (EVar "isEPSet") (EVar "lit")) (EApp (EVar "isEPProduct") (EVar "lit"))))
(DTypeSig true "shapeOf" (TyFun (TyCon "Param") (TyCon "String")))
(DFunDef false "shapeOf" ((PCon "PProduct" PWild)) (ELit (LString "axes; write them by name, as in `Host=\"example.com\"`")))
(DFunDef false "shapeOf" ((PCon "PSet" PWild)) (ELit (LString "sets of names; write one such as `{\"GET\"}`")))
(DFunDef false "shapeOf" (PWild) (ELit (LString "patterns; write one such as `\"example.com/*\"`")))
(DTypeSig true "qualifierDomainTop" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "Param"))))
(DFunDef false "qualifierDomainTop" ((PCons (PVar "top") PWild) PWild) (EVar "top"))
(DFunDef false "qualifierDomainTop" ((PList) (PVar "lits")) (EApp (EVar "literalDomainTop") (EVar "lits")))
(DTypeSig true "unlabelledBeside" (TyFun (TyApp (TyCon "List") (TyCon "Param")) (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unlabelledBeside" ((PCons PWild PWild) PWild PWild) (EListLit))
(DFunDef false "unlabelledBeside" ((PList) (PVar "top") (PVar "lits")) (ELetGroup ((lgb "labelOf" (clause ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPIn" (PVar "l") PWild PWild) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None"))))) (lgb "literalOf" (clause ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPLit" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm PWild () (EVar "None")))))) (EMatch (ETuple (EApp (EApp (EMethodRef "filterMap") (EVar "labelOf")) (EVar "lits")) (EApp (EApp (EMethodRef "filterMap") (EVar "literalOf")) (EVar "lits"))) (arm (PTuple (PCons (PVar "l") PWild) (PCons (PVar "s") PWild)) ((GBool (EBinOp "/=" (EApp (EVar "orderKey") (EVar "top")) (ELit (LString ""))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the literal ")) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "s")))) (ELit (LString " has no label, so it compares text, and `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` compares another way; write `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "escStr") (EVar "s")))) (ELit (LString "`"))))) (arm PWild () (EListLit)))))
(DTypeSig false "literalDomainTop" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "Param")))
(DFunDef false "literalDomainTop" ((PVar "lits")) (EIf (EApp (EApp (EVar "allList") (EVar "isEPSet")) (EVar "lits")) (EApp (EVar "PSet") (EVar "None")) (EApp (EVar "PPrefix") (EVar "None"))))
(DTypeSig false "isEPSet" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isEPSet" ((PCon "EPSet" PWild)) (EVar "True"))
(DFunDef false "isEPSet" (PWild) (EVar "False"))
(DTypeSig true "isEPProduct" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isEPProduct" ((PCon "EPProduct" PWild)) (EVar "True"))
(DFunDef false "isEPProduct" (PWild) (EVar "False"))
(DTypeSig true "standsForAuthority" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "standsForAuthority" ((POr (PCon "EPName" PWild) (PCon "EPArg" PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "standsForAuthority" ((POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPProduct" PWild) (PCon "EPIn" PWild PWild PWild))) (EVar "False"))
(DTypeSig true "axisNamesArgument" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyCon "Bool")))
(DFunDef false "axisNamesArgument" ((PVar "axes")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "standsForAuthority") (EApp (EVar "snd") (EVar "a"))))) (EVar "axes")))
