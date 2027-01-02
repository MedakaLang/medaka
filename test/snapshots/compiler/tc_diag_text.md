# META
source_lines=2839
stages=DESUGAR,MARK
# SOURCE
-- tc_diag_text: the context-free message text of the typechecker: every message, help and fix
-- builder, diagnostic key (`locKey`, `msgAtKey`, `locGoalKey`) and rewrite of diagnostic text
-- (`writtenDiag`, `prependFinding`) whose operands are values (`Mono`, `Ty`, atoms, kinds,
-- `IfaceRef`, `Loc`, AST nodes, names) and whose closure is the data modules, `tc_mono`, `repr`, the
-- AST and the effect leaves; no row takes a context record, an environment or a cell.
--
-- Spec: ERROR-QUALITY.md; A5. Precedent: GHC.Tc.Errors.Ppr (unsourced here: a leaf that
-- imports only Tc.Errors, Tc.Types and TcType); Medaka has text builders without a message data
-- type, so a diagnostic's code is still passed at each emit site.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_state`, `tc_env`,
-- `tc_diag`, `tc_scope`, `tc_unify`, `tc_decls_variance`, `tc_decls_types`, `tc_decls`,
-- `tc_foreign`, `tc_solve_givens`, `tc_solve_entail`, `tc_solve`, `tc_solve_check`, `tc_shadow`,
-- `tc_grants`, `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`,
-- `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_decl_envs.{Kind(..), RecordInfo}
import types.tc_boundary_goals.{DeclaringBinder(..)}
import types.tc_mono.{
  cohPpPair, dedupI, findTvName, monoUnboundIds, firstIdConflict,
  headIdConflict, HeadClash(..), headMonoNode, headTyconMono, headTyconNameMono,
  isPreludeOrigin, recordOwnerModule, recordResultMono, isUnboundTvar
}
import types.tc_bodies.{MethodBodyKind(..)}
import types.tc_impl_match.{CohFinding(..)}
import types.type_spelling.{TypeScope, labelIn, qualifyTypes}
import frontend.ast.{
  isPreludeSpelling,
  authTermsSurface,
  EffAtomTy(..),
  EffParamTy(..),
  Expr(..),
  isI64Head,
  KindAnn(..),
  kindAnnSource,
  Lit(..),
  Loc(..),
  patternMark,
  qualifierSource,
  TabKey(..),
  tabKeyName,
  Ty(..),
  TyConOrigin(..),
}
import frontend.exhaust.{DeadAlt(..)}
import types.repr.{
  TypeNames,
  noTypeNames,
  typeNameOf,
  typeNamesOf,
  normalize,
  IfaceRef(..),
  Mono(..),
  ppAuthority,
  ppConName,
  ppEach,
  ppEffArgFmt,
  ppEffInsideTy,
  ppEffAtomTy,
  ppEffvarName,
  ppGo,
  ppMono,
  ppMonoIn,
  ppMonosShared,
  ppPredArgsShared,
  ppTy,
  ppTyAtom,
  tupleHeadTagTc,
}
import types.registry.{HeadKey, headKeyOfCon}
import list.{filterMap, findMap, last, take}
import char.{isLowerAscii}
import string as S
import string.{split, trimLeft}
import support.diag_codes.{DiagCode(..)}
import types.publish.{TcDiag(..), Behind(..), RowLeak, tcCode}
import support.foreign_names.{lowerTypeHelp}
import support.util.{
  anyList,
  contains,
  dedup,
  dedupBy,
  escStr,
  filterList,
  isEmptyL,
  isNonEmptyL,
  joinWith,
  listLen,
  reverseL,
  setRefName,
  sortUniqS,
  splitOnChar,
  startsWith,
}
import types.effect_rows.{
  atomsAsWritten, originPhrase, originPhraseIn, Atom(..), atomAuth, atomKey,
  atomLabel, atomLabelOf, effLabelName, effLabelOrigin, Effvar(..), entriesText,
  renderAtoms
}
import types.effect_authority.{
  authConsts, authIsTop, authNorm, authvarName, Authority(..)
}
import types.effect_domain.{
  Param(..), PathRefusal(..), drender, dsub, isStarPattern, isSubTop,
  pathRefusal, orderKey, retagParam
}

-- The directed judgment `required <= allowed` failed against an allowed row the
-- body cannot solve: a signature's own row variable, or a row the caller
-- supplies through an argument or callback. The message names what escaped
-- (concrete labels, or the caller's whole row) and the two honest repairs,
-- because the same judgment now covers what several site-specific checks used
-- to explain separately. [required, allowed] are rendered with one shared
-- variable-naming context so the two rows spell a shared tail the same way.
export
effectInclusionMsg : String -> List Atom -> List String -> String
effectInclusionMsg name escaping [required, allowed] =
  if isNonEmptyL escaping then
    let labels = renderAtoms escaping
    "`\{name}` performs <\{labels}> on a caller-chosen row \{rowText allowed}; \{declareRemedy labels allowed}, or perform it through an argument"
  else
    "`\{name}` runs the caller-chosen row \{rowText required} where only \{rowText allowed} is allowed; declare it on the arrow that runs it, `-> \{rowText required} ...`"
effectInclusionMsg name _ rows =
  "cannot prove effect row inclusion in `\{name}`: \{joinWith ", " rows}"

-- The help when [name], a method of the prelude's sequencing interfaces by its
-- spelling, stores its argument in a type whose arrows are pure: an `impl` cannot
-- change the signature `effectInclusionMsg` asks to change.  Empty for any other.
export
storedFunctionHelp : String -> String
storedFunctionHelp name = match sequencingIfaceOf name
  None => ""
  Some iface =>
    "a type that stores a function to run later takes the function's row as a parameter, as in `data Later (e : Effect) a = Later (Unit -> <e> a)`, and implements `Deferred\{iface}` instead of `\{iface}`"

sequencingIfaceOf : String -> Option String
sequencingIfaceOf "map" = Some "Mappable"
sequencingIfaceOf "ap" = Some "Applicative"
sequencingIfaceOf "andThen" = Some "Thenable"
sequencingIfaceOf _ = None

-- A bare tail renders without brackets; the prose reads better with them.
rowText : String -> String
rowText s = if stringSlice 0 1 s == "<" then s else "<\{s}>"

-- The repair, spelled against the row as the message rendered it: a bare tail
-- gains the labels beside its variable; a row that already has labels gains one.
declareRemedy : String -> String -> String
declareRemedy labels allowed =
  if stringSlice 0 1 allowed == "<" then
    "declare <\{labels}> in that row"
  else
    "declare it, `<\{labels} | \{allowed}>`"

export
patternIndexMsg : Authority -> String
patternIndexMsg term =
  let t = authorityTermTextIn (Ref noTypeNames) (Ref 0) term
  "a pattern-ranging `Authority L*` index is equated with \{t}, which is not a pattern; write a pattern there, a text that ends in `*`"

export
renderFlatRow : (List Atom, List (Ref Effvar)) -> String
renderFlatRow f =
  let ctx = Ref noTypeNames
  ppEffArgFmt
    (renderAtomsOrEmpty (fst f))
    (joinWith " | " (map (m => ppEffvarName ctx m) (snd f)))

renderAtomsOrEmpty : List Atom -> String
renderAtomsOrEmpty [] = ""
renderAtomsOrEmpty ls = renderAtoms ls

export
joinMismatchMsg : String -> String -> String
joinMismatchMsg a b =
  "effect rows \{a} and \{b} cannot be made equal: each carries an effect variable the other has no room for; keep the method's effect variables distinct, or join them in the result index, `f (e | e2) b`"

-- [closed] ends in no effect variable, so it is one fixed row.  Inference gives a
-- function with no written type such a row, and only a written type leaves it open.
export
closedJoinMismatchMsg : String -> String -> String
closedJoinMismatchMsg open closed =
  "effect rows \{open} and \{closed} cannot be made equal: \{closed} is closed, so it has no room for the effect variable of \{open}; write the open row in the type of the function that makes it, as a signature or, for a local function, as an annotation on its lambda, `f = ((x => ...) : A -> F \{open} B)`"

-- What a refusal of a value as built outside a root says to do, after what it finds.
export
pastRootHelp : String -> String
pastRootHelp advice = "\{advice}; or widen the declared row to the label bare"

-- Of a local function whose result is built from a root the caller chooses.
export
unreadResultNote : String -> String -> String
unreadResultNote f root =
  "what the local function `\{f}` returns is not read, so it keeps no bound; write it as a lambda where it is used, or as a top-level function that takes `\{root}` and returns a `String @\{root}`"

-- Of a local function with a root of its own, [r], that calls itself at another.
export
selfCallNote : String -> String -> String
selfCallNote f r =
  "`\{f}` is a local function that calls itself with another `\{r}`, and the calls a local function makes to itself share one; write `\{f}` as a top-level function with the same signature"

export
rowLeakMsg : RowLeak -> String
rowLeakMsg leak =
  "performs <\{entriesText leak.rlPerformed}> where only <\{entriesText leak.rlAllowed}> is allowed\{leak.rlWhy}"

-- ERROR-QUALITY.md: deliberately NOT `rowLeakMsg`'s wording.  "Effectful value used
-- where <> is allowed, but it performs <Stdout>" is the ARROW message and reads as a lie
-- here — nothing is being performed at the point of mismatch; two types simply differ.
-- Symmetric phrasing because `unify` has no expected/actual role.
export
indexRowMismatchMsg : String -> List Atom -> List Atom -> String
indexRowMismatchMsg here l1 l2 =
  "effect index mismatch: <\{renderAtoms l1}> vs <\{renderAtoms l2}>; an effect row in a type argument is invariant, so write the same row on both sides or use a row variable, \{openRowHint l1}\{sharedLabelClause here "one" l1 "other" l2}"

-- The "make it row-polymorphic" spelling for a row that may be EMPTY: `<>` has no
-- labels, so the naive `<\{renderAtoms l1} | e>` renders the un-writable `< | e>`.
openRowHint : List Atom -> String
openRowHint [] = "`e`"
openRowHint atoms = "`<\{renderAtoms atoms} | e>`"

-- ERROR-QUALITY.md: symmetric phrasing, because `unify` cannot name a culprit
-- side here; the remedy names the seams where a purer value IS accepted.
export
closedRowMismatchMsg : String -> List Atom -> List Atom -> String
closedRowMismatchMsg here l1 l2 =
  "effect rows <\{renderAtoms l1}> and <\{renderAtoms l2}> cannot be made equal: the two values must have one type, and this position neither widens nor narrows a row; write the same row on both sides\{sharedLabelClause here "one" l1 "other" l2}"

export
patternDomainMsg : String -> String -> String
patternDomainMsg written l =
  "`\{written}` ranges over patterns, but `\{l}` is not a `Prefix` domain and has none; drop the `*`"

export
qualifierShapeMsg : String -> String -> String
qualifierShapeMsg n shape = "`\{n}` ranges over \{shape}"

-- [joined]: a field names the parameter, but only as one term of a join, whose value may
-- come from any other term.
export
phantomExportMsg : String -> String -> String -> Bool -> String
phantomExportMsg tyName ctor p True =
  "constructor `\{ctor}` of public type `\{tyName}` names its authority parameter `\{p}` only inside a join, which carries none of its terms, so another module could invent an authority; export `\{tyName}` abstractly with `export data`, or give `\{ctor}` a field that carries `\{p}` alone"
phantomExportMsg tyName ctor p False =
  "constructor `\{ctor}` of public type `\{tyName}` carries its authority parameter `\{p}` in no field, so another module could invent an authority; export `\{tyName}` abstractly with `export data`, or give `\{ctor}` a field that carries `\{p}`"

export
authorityParamAsRowMsg : String -> String -> String
authorityParamAsRowMsg name p =
  "type `\{name}` declares `\{p}` as an authority, but a field uses it as an effect row; write a different variable for the row"

export
authorityParamAsTypeMsg : String -> String -> String
authorityParamAsTypeMsg name p =
  "type `\{name}` declares `\{p}` as an authority, but a field uses it as a type; write a different variable for the type"

export
ifaceParamAuthorityKindMsg : String -> String -> String
ifaceParamAuthorityKindMsg name p =
  "interface `\{name}` declares `\{p}` as an authority, but an interface parameter is a type or a graded constructor; index a data type with `(\{p} : Authority L)` and implement the interface for it"

export
unannotatedRowParamMsg : String -> String -> String
unannotatedRowParamMsg name p =
  "type parameter `\{p}` of `\{name}` is used as an effect row, but its head does not declare it one; declare the head as `\{name} (\{p} : Effect) ...`"

export
typeParamAsRowMsg : String -> String -> String
typeParamAsRowMsg name p =
  "type parameter `\{p}` of `\{name}` is declared `(\{p} : Type)` but is used as an effect row; declare it `(\{p} : Effect)`"

export
mixedVariableMsg : String -> String
mixedVariableMsg n =
  "`\{n}` is written both as an effect row and as a type; a variable has one kind, so give the row or the type another name"

export
effectParamAsTypeMsg : String -> String -> String
effectParamAsTypeMsg name p =
  "type parameter `\{p}` of `\{name}` is declared `(\{p} : Effect)` but is used as an ordinary type; drop the annotation, or move `\{p}` into an effect position such as `Unit -> <\{p}> a`"

export
effectArrowOnDataHeadMsg : String -> String -> KindAnn -> String
effectArrowOnDataHeadMsg name p k =
  "type parameter `\{p}` of `\{name}` is declared with kind `\{kindAnnSource k}`, but an arrow kind containing `Effect` is allowed on interface heads only; declare it `Effect` or an Effect-free kind"

export
ifaceSlotDeclaredTypeMsg : String -> String -> KindAnn -> String
ifaceSlotDeclaredTypeMsg name p k =
  "type parameter `\{p}` of interface `\{name}` is declared `(\{p} : \{kindAnnSource k})`, but a method uses one of its `Type` slots as an effect row; declare that slot `Effect`"

export
ifaceParamEffectKindMsg : String -> String -> String
ifaceParamEffectKindMsg name p =
  "type parameter `\{p}` of interface `\{name}` is declared `(\{p} : Effect)`, but an interface parameter is a type constructor; write `(\{p} : Effect -> Type -> Type)` for an effect-indexed constructor"

export
unannotatedGradedParamMsg : String -> String -> List Kind -> String
unannotatedGradedParamMsg name p inferred =
  "type parameter `\{p}` of interface `\{name}` is used as an effect-indexed constructor, but its head does not declare it one; declare the head as `\{name} (\{p} : \{renderKindArrow inferred}) ...`"

export
requiresKindMsg : String -> String -> String
requiresKindMsg name sh =
  "interface `\{name}` requires `\{sh}` at a parameter whose kind differs from `\{sh}`'s own, and there is no coercion between `Type` and `Effect`; declare both heads at the same kind"

-- #1103: the UNCOVERED-ATOMS arm now covers ordinary top-level signatures as
-- well as interface methods, and the two cases get DIFFERENT prose — a top-level
-- function has no interface to name and no impl to blame.  The interface wording
-- is byte-frozen (`test/typecheck_error_fixtures/iface_effvar_arg_*.tc.golden`
-- pin it).  There is no `None` counterpart for `argOnlyEffVarMsg`: the
-- argument-only arm is method-only, see `checkArgEffVars`.
export
argAtomsMsgFor : Option String -> String -> String -> List Atom -> String
argAtomsMsgFor (Some iface) mname v esc = argAtomsUncoveredMsg iface mname v esc
argAtomsMsgFor None fname v esc = argAtomsUncoveredFnMsg fname v esc

argAtomsUncoveredFnMsg : String -> String -> List Atom -> String
argAtomsUncoveredFnMsg fname v esc =
  "effect variable <\{v}> in function `\{fname}` carries <\{renderAtoms esc}> at an argument position, but a row carrying <\{v}> does not include it; declare <\{renderAtoms esc}> at every row where <\{v}> appears"

export
argOnlyEffVarMsg : String -> String -> String -> String
argOnlyEffVarMsg iface mname v =
  "argument-only effect variable <\{v}> in method `\{mname}` of interface `\{iface}`: it rides an argument but appears in none of the method's own effect rows; thread it through the method's row, `-> <\{v}> ...`"

argAtomsUncoveredMsg : String -> String -> String -> List Atom -> String
argAtomsUncoveredMsg iface mname v esc =
  "effect variable <\{v}> in method `\{mname}` of interface `\{iface}` carries <\{renderAtoms esc}> at an argument position, but a method row carrying <\{v}> does not include it; declare <\{renderAtoms esc}> at every row where <\{v}> appears"

renderEffTailVars : List String -> String
renderEffTailVars vs = joinWith ", " (map (v => "<\{v}>") vs)

export
-- The note for a text authority that reaches a label of the order [order]
-- (`path`, `program`) while it is still open, in the binding [fn].
authorityWholeLabelMsg : String -> String -> String
authorityWholeLabelMsg fn order =
  let within = if fn == "" then "" else "in `\{fn}`, "
  "Warning: \{within}the authority of this value is a text one not known here, and a text says nothing where a \{order} is compared: the \{order} authority it gives is the whole label"

-- The help of a refusal of a whole label of the order [order], for a reading
-- of the kind above at [at] in the binding [fn].  The refusal may have
-- another cause, and the help says so.
export
authorityWholeLabelCause : String -> String -> Option Loc -> String
authorityWholeLabelCause fn order at =
  let place = match at
    Some (Loc _ line _ _ _) => " at line \{line}"
    None => ""
  let reads =
    if fn == "" then
      "a text authority not known where it is used is read"
    else
      "`\{fn}` reads a text authority not known where it is used"
  "\{reads} as a whole \{order} label\{place}; if this row comes from there, \{authorityWholeLabelHelp order}"

-- The ways a text bound is kept at a label of the order [order].  Which of
-- them a place admits depends on where the authority's variable is declared,
-- so each names its condition and none is promised.
export
authorityWholeLabelHelp : String -> String
authorityWholeLabelHelp order =
  let example = if order == "program" then "git" else "dir/*"
  "a bound is kept by annotating the value (`(v : String @\"\{example}\")`), by writing it in place of the variable where a signature names the authority, or by indexing the value's type by the label it is used at"

-- The note for a text no pattern holds where a path is compared ([why]),
-- passed where a pattern is taken, in the binding [fn].
export
authorityUnheldMsg : String -> PathRefusal -> String
authorityUnheldMsg fn why =
  let within = if fn == "" then "" else "in `\{fn}`, "
  "Warning: \{within}no pattern holds this text where a path is compared, since \{textRefusalText why}: the authority it gives is the whole label"

-- The help of a refusal of a whole label, for a text of that kind at [at] in
-- the binding [fn].  The refusal may have another cause, and the help says so.
export
authorityUnheldCause : String -> PathRefusal -> Option Loc -> String
authorityUnheldCause fn why at =
  let place = match at
    Some (Loc _ line _ _ _) => " at line \{line}"
    None => ""
  let passes = if fn == "" then "a text is passed" else "`\{fn}` passes a text"
  "\{passes}\{place} that no pattern holds where a path is compared, since \{textRefusalText why}; if this row comes from there, \{authorityUnheldHelp why}"

export
authorityUnheldHelp : PathRefusal -> String
authorityUnheldHelp ClimbsOut = "write the text without the `..`"
authorityUnheldHelp (FinalDots dots) =
  if dots == ".." then
    "write the text without the `..`"
  else
    "end the text with a `/`"
authorityUnheldHelp NoSeparator =
  "begin what is appended to the directory with a `/`"

export
effectUndeterminedMsg : String -> String -> List String -> String
effectUndeterminedMsg iface mname vars =
  "under-determined effect variable \{renderEffTailVars vars} in method `\{mname}` of interface `\{iface}`: it appears only in the return type, pinned by no argument; use a concrete row such as `<Stdout>`, or thread it through a callback `a -> <e> b`"

export
kindName : Kind -> String
kindName KType = "Type"
kindName KRow = "Effect"
kindName (KAuth l pat) = "Authority \{effLabelName l}\{patternMark pat}"
kindName (KArrow d r) = "\{kindDomainName d} -> \{kindName r}"

-- An arrow on the left of an arrow is parenthesised, as `kindAnnSource` spells it.
kindDomainName : Kind -> String
kindDomainName (KArrow d r) = "(\{kindName (KArrow d r)})"
kindDomainName k = kindName k

-- A written constructor given [nArgs] type arguments where its position takes
-- [expected] (EFFECTS-SEMANTICS §6.4).  [written] is a raw head tag
-- (`ppConName`); the remedy depends on which side the count is wrong on.  A
-- remedy that writes arguments names them apart from [written] and from
-- [taken], the variables the written type already uses.
export
writtenKindArityMsg : String -> Int -> Int -> List String -> String
writtenKindArityMsg written expected nArgs taken =
  "`\{ppConName written}` expects \{countTypeArguments expected}, got \{intToString nArgs}; \{writtenKindArityFix (ppConName written) expected nArgs (written :: taken)}"

countTypeArguments : Int -> String
countTypeArguments n = "\{intToString n} type \{argumentNoun n}"

writtenKindArityFix : String -> Int -> Int -> List String -> String
writtenKindArityFix written expected nArgs taken
  | nArgs > expected = "remove the extra \{argumentNoun (nArgs - expected)}"
  | nArgs == 0 && listLen fresh >= expected && startsWith "(" written =
    "write `(\{joinWith ", " (take expected fresh)})`"
  | nArgs == 0 && listLen fresh >= expected =
    "write `\{written} \{joinWith " " (take expected fresh)}`"
  | otherwise = "supply the missing \{argumentNoun (expected - nArgs)}"
  where
    fresh = filter (n => not (contains n taken)) missingArgNames

missingArgNames : List String
missingArgNames = ["a", "b", "c", "d", "e", "f", "g", "h", "k", "m", "n", "p"]

-- A written type whose kind is not the one its position takes (§6.4), where
-- the mismatch is not a count of arguments.
export
writtenKindMismatchMsg : String -> Kind -> Kind -> String
writtenKindMismatchMsg written got want =
  "`\{written}` has kind `\{kindName got}`, but a type of kind `\{kindName want}` is expected here; write a type of that kind"

export
renderKindArrow : List Kind -> String
renderKindArrow ks = joinWith " -> " (map kindDomainName ks ++ ["Type"])

-- [ctor] is a RAW head tag and must reach the reader through `ppConName` — a tuple
-- head arrives as `__tuple2__`, and leaking that is exactly what ppConName exists to
-- prevent.
export
implKindMismatchMsg : String ->
  String ->
  Int ->
  List Kind ->
  List Kind ->
  String
implKindMismatchMsg iface ctor nApplied want got =
  "instance head has the wrong kind for interface `\{iface}`: its type parameter \{indexedKindClause want}, but \{implHeadKindClause ctor nApplied got}; \{implKindMismatchFix iface ctor nApplied want}"

-- What an interface's parameter of the slot kinds [want] is: graded where a slot is
-- an effect row, and otherwise indexed by the authorities its kind names.
indexedKindClause : List Kind -> String
indexedKindClause want
  | takesRow want = "is graded, kind `\{renderKindArrow want}`"
  | otherwise = "has kind `\{renderKindArrow want}`"

takesRow : List Kind -> Bool
takesRow want = any isRow want
  where
    isRow KRow = True
    isRow (KType | KAuth _ _ | KArrow _ _) = False

-- The "but …" clause: an UNAPPLIED head states its own kind; a partially applied one
-- (`impl I (Async e)` — the fixed-row shape a graded interface forbids) must say so,
-- because the leftover kind is NOT the constructor's kind and reporting it as such is
-- simply false (`Async` is `Row -> Type -> Type`; `Async e` is `Type -> Type`).
argumentNoun : Int -> String
argumentNoun n = if n == 1 then "argument" else "arguments"

implHeadKindClause : String -> Int -> List Kind -> String
implHeadKindClause ctor nApplied got
  | nApplied <= 0 = "`\{ppConName ctor}` has kind `\{renderKindArrow got}`"
  | otherwise =
    "this head applies \{intToString nApplied} \{argumentNoun nApplied} to `\{ppConName ctor}`, leaving kind `\{renderKindArrow got}`"

-- The remedy, conditioned on which mistake was actually made.  Telling an author who
-- wrote `impl GThenable Box` to "write `impl GThenable Box`" is a tautology — that
-- advice is only useful when the head was APPLIED, where dropping the argument is
-- literally the fix.
implKindMismatchFix : String -> String -> Int -> List Kind -> String
implKindMismatchFix iface ctor nApplied want
  | nApplied > 0 && not (takesRow want) =
    "an instance covers every index, so write `impl \{iface} \{ppConName ctor}` with no arguments"
  | not (takesRow want) =
    "use a type whose parameters have the interface's kinds as the head"
  | nApplied > 0 =
    "a graded interface binds the whole row-indexed family, so write `impl \{iface} \{ppConName ctor}` with no arguments"
  | otherwise =
    "give `\{ppConName ctor}` a parameter used in an effect position at each `Row` slot, such as a field `Unit -> <e> a`, or implement a non-graded interface for it"

-- A saturated TUPLE head, which needs its own message: a tuple is kind `Type` and cannot
-- be given a row parameter, so the ordinary "add a `Unit -> <e> a` field" remedy would
-- send the author after something that does not exist.
export
implTupleHeadKindMsg : String -> Int -> List Kind -> String
implTupleHeadKindMsg iface n want =
  "instance head `\{ppConName (tupleHeadTagTc n)}` has the wrong kind for interface `\{iface}`: its type parameter \{indexedKindClause want}, but a tuple is kind `Type`; \{if takesRow want then "implement a non-graded interface for it, or use a row-indexed data type as the head" else "use a type whose parameters have the interface's kinds as the head"}"

-- A qualifier written on a type other than `String`.
export
boundOffTextMsg : Ty -> List EffParamTy -> String
boundOffTextMsg ty ps =
  "the bound `\{qualifierSource escStr ps}` is written on `\{ppTy ty}`, and only a `String` lies within a bound"

-- [moved]: the type with the bound on the `String` it ends in, where it ends in one.
export
boundOffTextHelp : Option Ty -> String
boundOffTextHelp (Some moved) =
  "write the bound on the text, as `\{ppTy moved}`"
boundOffTextHelp None = "write the bound on a `String`, or drop it"

export
binderDomainTypeMsg : String -> String -> String
binderDomainTypeMsg n ty =
  "named argument `\{n}` has type `\{ty}` but is written with a domain, and only a `String` argument has an authority; give `\{n}` the type `String` or drop the domain"

export
binderTypeMsg : String -> String -> String
binderTypeMsg n ty =
  "named argument `\{n}` has type `\{ty}`, but an effect atom names it as an authority, and only a `String` argument can be one; give `\{n}` the type `String` or write the label bare"

export
binderDomainMsg : String -> String
binderDomainMsg n =
  "authority `\{n}` is used at labels from different domains, and one authority has one domain; name a second binder for the other label"

-- [orders] are the two order keys (`orderKey`), the lesser first.
export
binderOrderMsg : String -> (String, String) -> String
binderOrderMsg n (a, b) =
  "authority `\{n}` is used at a label that compares \{orderWord a} and at one that compares \{orderWord b}, and one pattern admits different strings in each; name a second binder for the other label"

orderWord : String -> String
orderWord "path" = "paths"
orderWord "program" = "program names"
orderWord "axes" = "axis by axis"
orderWord _ = "text"

-- [diags] (newest first, as the sticky list holds them) in push order, deduplicated
-- per goal.
export
stickyDiagsInPushOrder : List (String, TcDiag) -> List (String, TcDiag)
stickyDiagsInPushOrder diags = dedupBy tcDiagGoalKey (reverseL diags)

export
tcDiagGoalKey : (String, TcDiag) -> String
tcDiagGoalKey (mid, TcDiag code _ loc msg _ _ _) =
  "\{mid}|\{code}|\{locGoalKey loc}|\{msg}"

export
authorityIndexMsg : Authority -> Authority -> String
authorityIndexMsg a b =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let sa = authorityTermTextIn ctx cnt a
  let sb = authorityTermTextIn ctx cnt b
  let (x, y) = if sa <= sb then (sa, sb) else (sb, sa)
  "authority index mismatch: \{x} vs \{y}; an authority in a type argument is invariant, so write the same index on both sides, or one variable in place of both"

-- Two indices that an equation would make one authority, of different orders.
-- [orders]: the order key of each (`orderKey`), in the terms' own order.
export
authorityOrderMsg : Authority -> Authority -> (String, String) -> String
authorityOrderMsg a b (oa, ob) =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let said = match (writtenAuthority ctx cnt a, writtenAuthority ctx cnt b)
    -- One name a signature wrote at two labels is two variables, and the
    -- second would print under a letter.
    (Some sa, Some _) if sameBinderName a b =>
      "\{sa} is used at a label that compares \{orderWord oa} and at one that compares \{orderWord ob}"
    (Some sa, Some sb) =>
      "\{sa} compares \{orderWord oa} and \{sb} compares \{orderWord ob}"
    (Some sa, None) =>
      "\{sa} compares \{orderWord oa} and what it meets here compares \{orderWord ob}"
    (None, Some sb) =>
      "\{sb} compares \{orderWord ob} and what it meets here compares \{orderWord oa}"
    (None, None) =>
      "an authority that compares \{orderWord oa} meets one that compares \{orderWord ob} here"
  "authority index mismatch: \{said}; one pattern admits different strings in each, so the two are different authorities however they are spelt"

-- [q] as a message names it, when the program wrote it.  A variable no
-- signature names would be named by a letter the program does not hold.
writtenAuthority : Ref TypeNames -> Ref Int -> Authority -> Option String
writtenAuthority ctx cnt q = match authNorm q
  AVar cell if isNone (authvarName cell) => None
  _ => Some (authorityTermTextIn ctx cnt q)

-- Whether [a] and [b] are two variables of one written name.
sameBinderName : Authority -> Authority -> Bool
sameBinderName a b = match (authNorm a, authNorm b)
  (AVar x, AVar y) => isSome (authvarName x) && authvarName x == authvarName y
  _ => False

-- An index row's atom its other side cannot absorb must lie within that
-- side's authority for the label: coverage, not equality.
export
authorityCoverMsg : Authority -> Authority -> String
authorityCoverMsg lower upper =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let lo = authorityTermTextIn ctx cnt lower
  let hi = authorityTermTextIn ctx cnt upper
  "authority index mismatch: \{lo} is not covered by \{hi}; stay within \{hi}, or widen the row's authority for the label"

-- An authority as a message names it: the top as the whole domain, a term
-- as it is written, under a naming context shared by every term of one
-- message, so two distinct variables with one binder name read apart.
export
authorityTermTextIn : Ref TypeNames -> Ref Int -> Authority -> String
authorityTermTextIn ctx cnt q =
  if authIsTop q then "the whole domain" else ppAuthority ctx cnt q

-- A residual of [callee]'s inferred scheme that this use does not satisfy:
-- the relation is the callee's, so the bound is not one this binding wrote.  [why] is
-- what keeps a value out that would read as within it, or nothing.
export
residualFailureMsg : String -> String -> String -> String -> String
residualFailureMsg callee lo hi why =
  "`\{callee}` needs \{lo} to lie within \{hi} here, but this use does not satisfy it; pass values whose authorities do\{why}"

-- The same where the element [p] of the lower side compares in another order than
-- [upper], an element of the bound that renders as [hi]; [label]: the label that reads a
-- literal in [p]'s order.
export
residualOrderMsg : String -> String -> Option String -> Param -> Param -> String
residualOrderMsg callee hi label upper p =
  "`\{callee}` needs \{trimLeft (drender p)}, which compares \{orderWord (orderKey p)}, to lie within \{hi}, which compares \{orderWord (orderKey upper)}; \{orderRemedy label upper}"

-- The pattern-ranging spelling of binder [n], on label [l] when it is known.
export
starSpelling : String -> Option String -> String
starSpelling n (Some l) =
  "`\{n}` pattern-ranging, `(\{n} : String @\{l}*)` or `(\{n} : Authority \{l}*)`"
starSpelling n None = "`\{n}` pattern-ranging, `@L*` or `Authority L*`"

-- ERROR-QUALITY.md: a distinct surface from BOTH `rowLeakMsg` (nothing is
-- being performed here) and `indexRowMismatchMsg` (that one is about a row
-- WRITTEN as a type argument; this one is about an ordinary function type that
-- happens to SIT in one, and its remedy is different — write the same row, or
-- move the value, not "make the type row-polymorphic").  Symmetric phrasing,
-- because `unify` has no expected/actual role to name one side the culprit.
--
-- #2109 (over-reject at the safe direction): the second sentence names the
-- ETA-EXPANSION recovery, because the `this does narrow acceptance in the sound
-- direction too` caveat on `paramVarianceGuard` (`tc_unify`) is otherwise INVISIBLE
-- to the person who hit it.  `handler : Ref (String -> <Stdout> Unit); handler = Ref noop` is
-- REJECTED while `handler = Ref (s => noop s)` is ACCEPTED — MEASURED, both at
-- this commit.  The two programs have identical semantics; the second is
-- accepted only because a lambda's latent row is still an unsolved variable, so
-- the closed~closed row arm is never reached.  That accident is now stated
-- as the remedy rather than left for the reader to rediscover.
--
-- The recovery is not A laundering hole, and that is measured, not assumed.
-- Eta-expanding in the UNSAFE direction still rejects: `handler : Ref (String ->
-- <> Unit); handler = Ref (s => shouty s)` fails with T-EFFECT-LEAK
-- (`Effectful value used where <> is allowed, but it performs <Stdout>`),
-- byte-identical to the un-expanded `Ref shouty`.  The open row the lambda
-- restores is still bounded by the slot, so eta-expansion buys back exactly the
-- narrowing direction and nothing else — which is why naming it here is safe.
--
-- No rule keyed on TYPES can separate the two directions at this seam:
-- `handler = Ref noop` (safe narrowing, #2109) and `alias = idr box` (the #1098
-- laundering) reach `paramVarianceGuard` with the SAME two Monos and render the
-- SAME row pair.  What separates them is expression-level provenance — a value
-- flowing INTO a cell being built here, versus an already-typed cell being
-- coerced — and that is now read where it is visible: a signed clause's body
-- is inferred RESULT-FIRST against its signature (`inferExpected`), so a fresh
-- construction meets the declaration while its slot is still a metavariable
-- and this guard abstains, while an already-typed cell still arrives closed
-- and is rejected here.  The eta-expansion recovery the message names is what
-- remains for the shapes result-first inference does not reach (an unsigned
-- binding, a lambda-argument head).
export
paramVarianceMismatchMsg : String -> List Atom -> List Atom -> String
paramVarianceMismatchMsg here l1 l2 =
  "effect row mismatch inside a non-covariant type argument: <\{renderAtoms l1}> vs <\{renderAtoms l2}>; the two rows must be equal here, so write the same row on both sides, or eta-expand a freshly built function, `(s => f s)`\{sharedLabelClause here "one" l1 "other" l2}"

-- A selected instance whose head writes another effect row than the type it
-- was selected for.  Both are rendered under one naming, so a variable the two
-- share prints once.
export
instanceRowsDifferMsg : String -> List Mono -> List Mono -> String
instanceRowsDifferMsg iface heads goals =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let head = joinWith " " (ppEach ctx cnt 3 heads)
  let goal = joinWith " " (ppEach ctx cnt 3 goals)
  "`impl \{iface} \{head}` is the instance for `\{iface} \{goal}`, and an instance holds only at the effect rows its head writes; the two differ in a row, so give this use the head's own type (an annotation fixes a row that is inferred) or declare the instance at this row"

-- An instance reached by unification whose head does not match the goal: the
-- two agree once rows and authority are left out, and differ in one of them.
export
instanceHeadDiffersMsg : String -> List Mono -> List Mono -> String
instanceHeadDiffersMsg iface heads goals =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let head = joinWith " " (ppEach ctx cnt 3 heads)
  let goal = joinWith " " (ppEach ctx cnt 3 goals)
  "`impl \{iface} \{head}` is the instance for `\{iface} \{goal}`, and it matches this use only with an effect row or an authority left out: where the head writes one type, the use has types that differ in one. An instance converts neither, so give those positions one type"

-- The report for a selected instance whose head is unqualified where the goal
-- carries a qualifier that is not its domain's top.
export
instanceQualifiersDifferMsg : String -> List Mono -> List Mono -> String
instanceQualifiersDifferMsg iface heads goals =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let head = joinWith " " (ppEach ctx cnt 3 heads)
  let goal = joinWith " " (ppEach ctx cnt 3 goals)
  let remedy = match heads
    [one] =>
      let bare = joinWith " " (ppEach ctx cnt 0 [one])
      "annotate the value at `\{bare}` to forget its authority, as in `(e : \{bare})`, or the container holding it at its type, as in `(xs : List \{head})`"
    _ => "use it at `\{head}`, where an annotation forgets its authority"
  "`impl \{iface} \{head}` is the instance for `\{iface} \{goal}`, and an instance of `\{iface}` holds only at the type its head writes, which carries no authority: through `\{iface}` it can hand on a value bounded by nothing, so \{remedy}, or declare the instance over a type variable where the qualifier sits so the qualifier travels with it"

-- The help of a goal with no instance where a constraint in scope, [stated], written
-- or reached through a superinterface, has the types of [goals], the goal or one it
-- was posed for.
export
constraintElsewhereHelp : String -> List Mono -> List Mono -> String
constraintElsewhereHelp iface stated goals =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let held = joinWith " " (ppEach ctx cnt 3 stated)
  let goal = joinWith " " (ppEach ctx cnt 3 goals)
  "the constraints in scope give `\{iface} \{held}`, which does not answer `\{iface} \{goal}`: the two differ in an effect row or an authority, and a constraint answers a goal only at its own; state the constraint at the goal's type"

export
elselessIfHelp : String
elselessIfHelp =
  "an `if` without `else` has type Unit, so add an `else` branch or make the `then` branch Unit"

-- One side of a `++` is a String and the other a number.
export
appendsNumber : Mono -> Mono -> Bool
appendsNumber a b =
  builtinHeadIs "String" a && isNumber b
    || isNumber a && builtinHeadIs "String" b

isNumber : Mono -> Bool
isNumber t = builtinHeadIs "Int" t || builtinHeadIs "Float" t

export
interpolateHelp : String
interpolateHelp =
  "`++` joins two strings; to put a number in one, interpolate it, as in `\"total: \\{n}\"`"

export
constrainedApplicationText : String -> String -> List String -> String
constrainedApplicationText app plain ifaces =
  let names = joinWith " and " (map (i => "`\{i}`") ifaces)
  "`\{app}` is a value whose type implements \{names}, and `\{plain}` is not"

-- The help where a function given to [callee] returns `Unit` and the prelude has another
-- function for that.
export
unitTwinText : String -> Option String
unitTwinText callee =
  if isPreludeSpelling "forEach" callee then
    Some
      "`forEach` takes a function that returns a `Thenable`, such as an `Option` or an `Async`; for one that returns `Unit`, write `each`"
  else
    None

-- ── same-spelling mismatch hint ─────────────────────────────
-- Fires ONLY when the two sides RENDER identically and some head inside them
-- carries two conflicting module identities — i.e. exactly the mismatch this
-- unit newly reports.  Both conditions matter: the render test is what makes
-- the hint appear where the message is otherwise unreadable, and the conflict
-- search is what lets it name the two modules instead of hand-waving.
--
-- It cannot move an existing golden, and that is structural rather than
-- lucky: `firstIdConflict` answers `Some` only where both origins are present
-- and differ, and before this unit every such pair UNIFIED — so no diagnostic
-- that exists today can reach this arm.  (The other in-tree source of two
-- identically-rendering sides, the `__tupleN__` rigid-vs-builtin forgery at
-- `unifyN`'s cross-population arms, is a `TRigid`: it carries no origin, so it
-- yields `None` here and its message is untouched.)
-- A program's own type may shadow a prelude type (#3465), so two sides whose
-- heads share a spelling but not an identity can also differ in shape
-- (`Result vs Result a b`): their heads are compared as well.
export
sameSpellingHint : String -> Mono -> Mono -> Option String
sameSpellingHint here a b = map (idConflictHelp here) (sameSpelledTypes a b)

sameSpelledTypes : Mono -> Mono -> Option HeadClash
sameSpelledTypes a b
  | ppMono a /= ppMono b = headIdConflict a b
  | otherwise = firstIdConflict a b

export
typeMismatchMsg : TypeScope -> Mono -> Mono -> String
typeMismatchMsg scope a b =
  let (left, right) = mismatchSides scope a b
  "type mismatch: \{left} vs \{right}"

-- The help for a mismatch of `Int` with `Float` at [n], an `Int` of the module [mid] that
-- another imports.  A module that its file's path names is called by the file.
export
exportedIntHelp : String -> String -> String
exportedIntHelp n mid =
  let file = optionOr mid (last (split "/" mid))
  let bare = optionOr n (last (split "." n))
  "`\{n}` is an `Int` in `\{file}`, as a whole number declared with no type is; write `\{bare} : Float` there, or `intToFloat \{n}` here"

-- The help for a call of [callee] whose function argument and the value beside it are in
-- each other's place, [functionFirst] where the function belongs first.
export
swappedArgumentsHelp : Option String -> Bool -> String
swappedArgumentsHelp callee functionFirst =
  let order =
    if functionFirst then
      "the function before the value"
    else
      "the value before the function"
  "\{option "this call" (n => "`\{n}`") callee} takes \{order}: these two arguments are in each other's place"

-- The help for a clash at a use of the local [n], which keeps one type because
-- evaluating its right-hand side performs.
export
performingLocalHelp : String -> String
performingLocalHelp n =
  "`\{n}` keeps one type for all its uses, because its right-hand side performs effects and is evaluated once; a function, `\{n} () = ...`, is evaluated at each call `\{n} ()` and may have another type at each"

-- The two sides of a mismatch as a message prints them (`qualifyTypes`).
export
-- Two types that differ without their qualifiers print without them: the
-- authority a `String` is at is not why it is no `Int`.
mismatchSides : TypeScope -> Mono -> Mono -> (String, String)
mismatchSides scope a b =
  let plain = renderedSides scope (unqualified a) (unqualified b)
  if fst plain == snd plain then renderedSides scope a b else plain

renderedSides : TypeScope -> Mono -> Mono -> (String, String)
renderedSides scope a b = match qualifyTypes scope [a, b]
  [left, right] =>
    (ppMonoIn (labelIn scope) left, ppMonoIn (labelIn scope) right)
  _ => (ppMono a, ppMono b)

-- [t] with every qualifier forgotten toward its plain type.
export
unqualified : Mono -> Mono
unqualified t = match normalize t
  TApp f x => TApp (unqualified f) (unqualified x)
  TFun d row r => TFun (unqualified d) row (unqualified r)
  TQual inner _ => unqualified inner
  TCon _ _ | TVar _ | TRigid _ | TEff _ | TAuth _ => t

-- One side is an `Option` of the other, as where what a lookup such as `head` or `get`
-- returns fills a slot for the value it may hold.  `unify` has no expected/actual
-- role, so the text names neither side as the position.
optionOfOtherHint : Mono -> Mono -> Option String
optionOfOtherHint a b
  | isOptionOf a b || isOptionOf b a =
    Some
      "one side is an `Option` of the other, a value that may be absent; match on `Some` and `None`, or give a default with `optionOr`"
  | otherwise = None

-- [opt] is the prelude's `Option` applied to a type that prints as [plain].
isOptionOf : Mono -> Mono -> Bool
isOptionOf opt plain = match normalize opt
  TApp h x => preludeHeadIs "Option" h && ppMono x == ppMono plain
  _ => False

-- One side is an `Array`, the other a `List`.  Their literals differ only by
-- the bars, and `unify` has no expected/actual role, so the text shows both
-- spellings and both conversions without naming a side as the position.
arrayListHint : Mono -> Mono -> Option String
arrayListHint a b
  | builtinHeadIs "Array" a && builtinHeadIs "List" b
    || builtinHeadIs "List" a && builtinHeadIs "Array" b =
    Some
      "one side is an `Array` and the other a `List`: `[|1, 2|]` is an array and `[1, 2]` a list; `array.fromList` makes an array of a list, and `toList` a list of an array"
  | otherwise = None

-- [t] is headed by the language's own type [name].
export
builtinHeadIs : String -> Mono -> Bool
builtinHeadIs name t = headTyconMono t == Some (headKeyOfCon OriginBuiltin name)

-- A hint for a mismatch between two shapes that commonly stand in for each
-- other: a value and its `Option`, an array and a list.
export
shapeMismatchHint : Mono -> Mono -> Option String
shapeMismatchHint a b =
  findMap
    (hint => hint a b)
    [
      optionOfOtherHint,
      optionResultHint,
      stringContainerHint,
      arrayListHint,
      intFloatHint,
      charHint,
      refHint,
    ]

stringCharsHelp : String
stringCharsHelp =
  "a `String` is not a container: `string.chars` gives the list of its characters, and `string.fromChars` makes a string of such a list"

-- One side is a `String`, the other a container of characters.
stringContainerHint : Mono -> Mono -> Option String
stringContainerHint a b
  | builtinHeadIs "String" a && holdsChars b
    || holdsChars a && builtinHeadIs "String" b = Some stringCharsHelp
  | otherwise = None
  where
    holdsChars t = match normalize t
      TApp _ x =>
        builtinHeadIs "Char" x
          && (isNone (headTyconMono t)
            || builtinHeadIs "List" t
            || builtinHeadIs "Array" t)
      _ => False

optionResultHint : Mono -> Mono -> Option String
optionResultHint a b
  | preludeHeadIs "Option" a && preludeHeadIs "Result" b
    || preludeHeadIs "Result" a && preludeHeadIs "Option" b =
    Some
      "one side is an `Option`, `Some x` or `None`, and the other a `Result`, `Ok x` or `Err e`; `okOr e` makes a `Result` of an `Option`, and `toOption` an `Option` of a `Result`"
  | otherwise = None

-- [t] is headed by the prelude's type [name].
preludeHeadIs : String -> Mono -> Bool
preludeHeadIs name t = match headMonoNode t
  TCon n o => n == name && isPreludeOrUnstamped o
  _ => False

-- One side is an `Int`, the other a `Float`: neither converts to the other by
-- itself.
intFloatHint : Mono -> Mono -> Option String
intFloatHint a b
  | builtinHeadIs "Int" a && builtinHeadIs "Float" b
    || builtinHeadIs "Float" a && builtinHeadIs "Int" b =
    Some
      "an `Int` is not converted to a `Float` by itself; write `intToFloat n`, or `floatToInt x` to drop a fraction"
  | otherwise = None

charHint : Mono -> Mono -> Option String
charHint a b
  | builtinHeadIs "Char" a && builtinHeadIs "String" b
    || builtinHeadIs "String" a && builtinHeadIs "Char" b =
    Some
      "`'a'` is a `Char` and `\"a\"` a `String`; `charToStr c` makes a string of a character"
  | otherwise = None

-- One side is a `Ref`, the other a value it does not hold a cell of.
refHint : Mono -> Mono -> Option String
refHint a b
  | isRef a /= isRef b && not (isUnboundTvar a || isUnboundTvar b) =
    Some
      "a `Ref` is a cell: `Ref 0` makes one and `!r` reads it, so only a name bound to a `Ref` can be written"
  | otherwise = None
  where
    isRef t = headTyconMono t == Some (headKeyOfCon OriginBuiltin "Ref")

-- One side is a function and the other a value: an argument was left out, or a
-- signature and its definition count their parameters differently.
export
functionValueHint : Mono -> Mono -> Option String
functionValueHint a b = match (normalize a, normalize b)
  (TFun _ _ _, TFun _ _ _) => None
  (TFun d _ _, other) => valueSide d other
  (other, TFun d _ _) => valueSide d other
  _ => None
  where
    valueSide d other
      | isUnboundTvar other = None
      | builtinHeadIs "Unit" d =
        Some
          "one side is a function that was not called; give it its argument, `()`"
      | otherwise =
        Some
          "one side is a function: a call is missing an argument or has two in the other order, or a definition and its signature take different numbers of parameters"

-- The help of a goal of the prelude's interface [iface] at [arg] that no impl
-- answers, where the type alone says what was meant: arithmetic on a string, on
-- a list or on what a statement returns, or a function where its result was
-- wanted.
export
shapeOfGoalHint : String -> Mono -> Option String
shapeOfGoalHint "Num" arg
  | builtinHeadIs "String" arg =
    Some
      "`+` adds numbers; join strings with `++`, and put a number in one as `\"total: \\{n}\"`"
  | builtinHeadIs "List" arg = Some "`+` adds numbers; join lists with `++`"
  | builtinHeadIs "Unit" arg = Some argumentInParens
shapeOfGoalHint "Semigroup" arg
  | builtinHeadIs "Unit" arg = Some argumentInParens
shapeOfGoalHint _ arg = match normalize arg
  TFun _ _ _ =>
    Some "this value is a function, so a call is probably missing an argument"
  _ => None

-- The help of `xs[i] := v` at a list.
export
listElementHint : Mono -> Option String
listElementHint target
  | builtinHeadIs "List" target =
    Some
      "a `List` has no element to set; `updateAt i x xs` of `list` makes the changed list, and `array.fromList` an `Array`"
  | otherwise = None

argumentInParens : String
argumentInParens =
  "a call takes its argument before an operator does; write `println (a ++ b)`"

-- The help of a field read on a value of no record type, which is how other
-- languages call a function on it.
export
noMethodsHelp : String -> String
noMethodsHelp fname =
  "a value has no methods; a function comes before its arguments, as in `\{fname} x`"

-- The help of a constraint on a type variable that is spelled as a built-in
-- type in lower case: `int` in a signature is any type.
lowerTypeNote : List String -> String
lowerTypeNote names = match findMap lowerTypeHelp names
  Some help => "; \{help}"
  None => ""

isPreludeOrUnstamped : TyConOrigin -> Bool
isPreludeOrUnstamped (OriginModule m) = m == "core"
isPreludeOrUnstamped _ = True

-- [here] is the module being checked.
idConflictHelp : String -> HeadClash -> String
idConflictHelp here (HeadClash { name, left, right }) =
  let phrase origin = match origin
    OriginModule m if m == here => "this module"
    _ => originPhrase origin
  let remedy =
    if isPreludeOrigin left || isPreludeOrigin right then
      "build this value with a constructor or function of the type this position expects"
    else
      "import the one you mean instead of declaring a second type with that name"
  "two different types share the name `\{name}`: one comes from \{phrase left}, the other from \{phrase right}; \{remedy}"

-- What tells apart two effect labels of one spelling in a message that prints both
-- rows: where each is declared.  [one] and [other] say which row is which, and [here] is
-- the module being checked.
export
sharedLabelClause : String ->
  String ->
  List Atom ->
  String ->
  List Atom ->
  String
sharedLabelClause here one xs other ys = match sharedLabel xs ys
  None => ""
  Some (x, y) =>
    let lead = if one == "one" then one else "the \{one}"
    "; two different effects share the name `\{atomLabel x}`: \{lead} comes from \{labelOriginPhrase here x}, the \{other} from \{labelOriginPhrase here y}"

sharedLabel : List Atom -> List Atom -> Option (Atom, Atom)
sharedLabel xs ys =
  findMap (x => map (y => (x, y)) (find (sharesLabelSpelling x) ys)) xs

-- Why a path in [xs] is not within the bound [ys] states for its label, when the two
-- print as if it were.
export
pathRefusalClause : List Atom -> List Atom -> String
pathRefusalClause xs ys =
  let refusalIn =
    x => do
      y <- find (y => atomKey x == atomKey y) ys
      authorityPathRefusal (atomAuth x) (atomAuth y)
  match findMap refusalIn xs
    Some why => "; \{pathRefusalText why}"
    None => ""

-- An element of [lower] that an element of [upper] holds is refused nowhere,
-- whatever keeps it out of the others.
export
authorityPathRefusal : Authority -> Authority -> Option PathRefusal
authorityPathRefusal lower upper = do
  los <- authConsts lower
  his <- authConsts upper
  let outside = filterList (lo => not (anyList (dsub lo) his)) los
  findMap (lo => findMap (pathRefusal lo) his) outside

-- The element of [lower] that the bound [upper] cannot admit because the two
-- compare in different orders (`dsubN`); None when the two compare one way,
-- or [upper] is a whole domain.  A whole domain in [lower] is no such
-- element: it is outside any narrower bound in every order.
export
orderRefusal : Authority -> Authority -> Option Param
orderRefusal lower upper = match (authConsts lower, authConsts upper)
  (Some los, Some (his@(_ :: _))) =>
    let foreign =
      p =>
        orderKey p /= ""
          && not (isSubTop p)
          && not (anyList (h => orderKey h == orderKey p) his)
    findMap (p => if foreign p then Some p else None) los
  _ => None

-- The text pattern of [lower] that the program bound [upper] cannot admit
-- because it holds paths as well as names: one with no `/` (`retagParam`).
export
namePatternRefusal : Authority -> Authority -> Option Param
namePatternRefusal lower upper = match (authConsts lower, authConsts upper)
  (Some los, Some ((bound@(PProgram (Some _))) :: _)) =>
    findMap
      (p => match p
        PPrefix (Some _) if isSubTop (retagParam bound p) => Some p
        _ => None)
      los
  _ => None

-- What a refusal says reached past a bound: the binding [name], or the value
-- at the refusal's place where it is in no named binding (a `test` or `prop`
-- body, a judgment the module's end makes).
export
refusalSubject : String -> String
refusalSubject "" = "the value here"
refusalSubject name = "`\{name}`"

-- [hi]: the bound as it renders.
export
namePatternRefusalMsg : String -> String -> Param -> String
namePatternRefusalMsg name hi p =
  let lo = trimLeft (drender p)
  "\{refusalSubject name} reaches the text \{lo}, which holds paths as well as program names, where its declared bound \{hi} holds program names alone; bound the value by `@Exec \{lo}`, or widen the declared bound to the label bare"

-- [hi]: the bound as it renders; [upper] one of its elements; [label]: the label that
-- reads a literal in [p]'s order.
export
orderRefusalMsg : String -> String -> Option String -> Param -> Param -> String
orderRefusalMsg name hi label upper p =
  "\{refusalSubject name} reaches \{trimLeft (drender p)}, which compares \{orderWord (orderKey p)}, where its declared bound \{hi} compares \{orderWord (orderKey upper)}; \{orderRemedy label upper}"

-- What to do where a value's order is not that of the element [upper] of its bound: a
-- text bound can be read in the value's order, under [label].
orderRemedy : Option String -> Param -> String
orderRemedy label upper =
  let remedy = match label
    Some l if orderKey upper == "" =>
      "so name the label in the bound, as in `@\{l} \{trimLeft (drender upper)}`"
    _ => "so a value of one is not within the other"
  "one pattern admits different strings in each, \{remedy}"

-- A qualifier's labelled literal whose label reads its pattern another way
-- than the qualifier's other terms do.
export
qualifierLabelOrderMsg : String -> Param -> Param -> String
qualifierLabelOrderMsg l own top
  | orderKey own == orderKey top =
    "`\{l}` and the qualifier's other terms are of different domains; a qualifier's terms are of one label's domain"
  | otherwise =
    "`\{l}` compares \{orderWord (orderKey own)} and the qualifier's other terms compare \{orderWord (orderKey top)}; a qualifier's terms are of one label's domain"

export
pathRefusalText : PathRefusal -> String
pathRefusalText ClimbsOut =
  "a `..` after a named directory is not resolved, because the directory can be a symlink"
pathRefusalText (FinalDots dots) =
  "the path's last component `\{dots}` names a directory, not a file whose name begins with `\{dots}`"
pathRefusalText NoSeparator =
  "a path with no `/` after the directory's name may be a sibling of the directory, and a `/` is read only where the append writes it"

-- The same of a text, where a path is compared.  Nothing says the text is a path, so no
-- directory or link is named.
textRefusalText : PathRefusal -> String
textRefusalText ClimbsOut = "a `..` there may lead anywhere"
textRefusalText (FinalDots dots) =
  "a last component `\{dots}` there is no name that begins with `\{dots}`"
textRefusalText NoSeparator = pathRefusalText NoSeparator

-- Why a text bound refuses a value it holds as text (EFFECTS-SEMANTICS §4.1).
export
textBoundRefusalText : PathRefusal -> String
textBoundRefusalText why =
  "the bound compares text, but a value it holds may be used where a path is taken, and \{textRefusalText why}"

-- The refusal of a container whose parts are bounded where its parts were read with no
-- bound: a value given for a part is read as a plain `String` before the container is met.
export
plainPartMsg : String -> String -> String
plainPartMsg name hi =
  "\{refusalSubject name} has a part read as a plain `String` where the type here bounds it by \{hi}; what is stored in place has one type, so write the bounded type on the value given for the part, as in `(value : T)` for a part of type `T`"

-- The refusal of a value of no known authority at the bound `*`, whose place writes
-- [hi]: an index where [isIndex].
export
starBoundMsg : String -> String -> Bool -> String
starBoundMsg name hi isIndex =
  let (place, remedy) =
    if isIndex then
      (
        "the value's type has the index",
        "write the index for the whole domain, `*` with no quotes",
      )
    else
      (
        "its declared bound is",
        "leave the bound out, since a plain `String` is a value of any authority",
      )
  "\{refusalSubject name} reaches the whole domain where \{place} \{hi}, which holds every text but the empty one; \{remedy}"

sharesLabelSpelling : Atom -> Atom -> Bool
sharesLabelSpelling a b = atomLabel a == atomLabel b && atomKey a /= atomKey b

labelOriginPhrase : String -> Atom -> String
labelOriginPhrase here = atomLabelOf >> effLabelOrigin >> originPhraseIn here

export
doRequiresMonadMsg : String
doRequiresMonadMsg =
  "`do` needs a value whose type implements `Thenable`, such as `Option` or `Result`; for IO sequencing use a bare indented block instead of `do`"

export
deferRequiresMonadMsg : String
deferRequiresMonadMsg =
  "`defer` needs a value whose type implements `DeferredThenable`, such as `Async`; for `Option`, `Result` or `List` use `do` instead"

-- SYMMETRIC complement of doRequiresMonadMsg: a `<-` bind reached a bare
-- (non-`do`) block.  `<-` is monadic-`do`-only; a bare indented block is IO
-- sequencing and does not allow it (language-design.md; "IO is not a monad").
export
bindOutsideDoMsg : String
bindOutsideDoMsg =
  "`<-` is only valid inside a `do` block; outside one, bind the value with `let x = ...`"

export
qualifierBinderTypeMsg : String -> String -> String
qualifierBinderTypeMsg n ty =
  "named argument `\{n}` has type `\{ty}`, but a qualifier names it as an authority, and only a `String` argument has one; qualify by a `String` argument or drop `\{n}` from the qualifier"

export
binderNoDomainMsg : String -> String
binderNoDomainMsg n =
  "the qualifier names `\{n}`, but no binder domain, effect atom or index in this signature gives it a domain; write one on the binder, `(\{n} : String @FileRead)`, or name the label it bounds, `<FileRead \{n}>`"

export
fieldBinderMsg : String -> String
fieldBinderMsg n =
  "`\{n}` is used as an authority, but an argument of a field's type binds none; give the type an `Authority` parameter, such as `(\{n} : Authority FileRead)`, and write the argument as `String @\{n}`"

export
nestedBinderMsg : String -> String
nestedBinderMsg n =
  "`\{n}` is used as an authority, but only a signature's own arguments bind one, not those of a function type inside it; bind `\{n}` on the signature, `(\{n} : String) ->`, and write the inner argument as `String @\{n}`"

export
joinDomainMsg : List String -> String
joinDomainMsg ns =
  "the joined qualifier \{qualifierSource escStr (map EPName ns)} joins authorities from different domains; qualify by authorities of one label's domain"

export
nameNotAuthorityMsg : String -> String
nameNotAuthorityMsg n =
  "`\{n}` is used as an authority, but nothing binds it as one; bind it as a named argument, `(\{n} : String) ->`, or an `Authority`-kinded index"

-- ppTy's own TyRow rendering (below, in the AST pretty-printer section) isn't
-- visible yet at this point in the file, so render the row body directly with
-- the SAME row-body renderer that feeds it (`ppEffInsideTy`, further down —
-- forward reference, fine: this module is resolved as a whole, not top-down).
export
rowKindMismatchMsg : List EffAtomTy -> List String -> String
rowKindMismatchMsg labels tail =
  "the row <\{ppEffInsideTy labels tail}> is written at a type-argument position that is not row-kinded; write an ordinary type here"

-- A written row as a report prints it: its atoms, its tail names, and the alias that
-- brings it to the place reported, where the text there does not write it.
public export data ShownRow =
  ShownRow (List EffAtomTy) (List String) (Option String)

broughtBy : Option String -> String
broughtBy = option "" (alias => ", which the alias `\{alias}` brings,")

-- A result that leads with a row and has a second row under it.  One arrow
-- carries one row, so the second is read by nothing.
export
rowUnderRowMsg : ShownRow -> ShownRow -> String
rowUnderRowMsg (ShownRow outer outerTail outerAlias) (ShownRow under underTail underAlias) =
  let written = map ppEffAtomTy outer
  let more = filter (atom => not (contains (ppEffAtomTy atom) written)) under
  let tails =
    outerTail ++ filter (name => not (contains name outerTail)) underTail
  let above = if outerAlias == underAlias then None else outerAlias
  "the row <\{ppEffInsideTy under underTail}>\{broughtBy underAlias} is written under the row <\{ppEffInsideTy outer outerTail}>\{broughtBy above}, and a result carries one row; write the atoms in one row, <\{ppEffInsideTy (outer ++ more) tails}>"

-- A row leading [place], an impl's head or a predicate's argument.
export
headRowMsg : String -> ShownRow -> String
headRowMsg place (ShownRow labels tail alias) =
  let row = "<\{ppEffInsideTy labels tail}>"
  "the row \{row}\{broughtBy alias} leads \{place}, where no arrow carries it: an instance is chosen by the type under the row, and a method performs what its interface's signature says; write the type without the row"

-- A row in a place no arrow reads one from: a type argument, a component, a
-- domain, a field.
export
strayRowMsg : ShownRow -> String
strayRowMsg (ShownRow labels tail alias) =
  let row = "<\{ppEffInsideTy labels tail}>"
  "the row \{row}\{broughtBy alias} is on no arrow here, so nothing would carry it; write it before the result of the arrow that performs it, as in `A -> \{row} B`"

-- A type alias applied to the wrong number of arguments — over-applied,
-- under-applied, or (got=0) used unapplied.  v1 requires a parameterized alias
-- to be saturated; an alias is not a first-class type constructor (DESIGN §3/§9
-- fork 2).  Deduped (pushTypeErrorOnce) since a signature's `Ty` is converted to
-- `Mono` repeatedly during inference.
export
aliasArityMsg : String -> Int -> Int -> String
aliasArityMsg n expected got =
  "type alias `\{n}` takes \{argumentCount expected} but is applied to \{intToString got}"

-- Count-correct `1 argument` / `2 arguments`.
argumentCount : Int -> String
argumentCount 1 = "1 argument"
argumentCount n = "\{intToString n} arguments"

-- A pattern slot (`Authority L*`) filled by a binder that ranges over the
-- whole domain: the caller could choose an exact element for it.
export
ordinaryInPatternSlotMsg : String -> String -> String
ordinaryInPatternSlotMsg n l =
  "`\{n}` ranges over every authority of `\{l}`, but it fills an `Authority \{l}*` slot, which takes only patterns; declare `\{n}` pattern-ranging, `(\{n} : String @\{l}*)` or `(\{n} : Authority \{l}*)`"

-- A pattern slot filled by a written exact element.
export
exactInPatternSlotMsg : String -> String -> String -> String
exactInPatternSlotMsg l written closed =
  "`\{written}` is an exact element of `\{l}`, but it fills an `Authority \{l}*` slot, which takes only patterns; write the least pattern that holds it, `\{closed}`, or `*`"

export
authorityAsTypeMsg : String -> String
authorityAsTypeMsg n =
  "`\{n}` is an authority binder but is used here as a type; write a different name for the type variable"

export
authorityTermAsTypeMsg : List EffParamTy -> String
authorityTermAsTypeMsg p =
  "the authority term `\{authTermsSurface escStr p}` is written where a type goes; it belongs in an `Authority`-kinded type argument such as `Handle \{authTermsSurface escStr p}`"

export
typeVarAsAuthorityMsg : String -> String -> String
typeVarAsAuthorityMsg n l =
  "`\{n}` is a type variable, but this slot is `Authority \{l}`; declare a parameter of the type as one in its head, `(\{n} : Authority \{l})`, or write an authority here: a binder's name, or a term such as `\"pattern/*\"` or `*`"

export
typeAsAuthorityMsg : String -> String -> String
typeAsAuthorityMsg ty l =
  "`\{ty}` is a type, but this slot is `Authority \{l}`; write an authority here: a binder's name, a literal of the label's domain, or `*`"

-- Names the offending type.  The report is per site (`pushTypeErrorOncePerSite`): a
-- signature elaborated twice folds into one diagnostic, while two bad slots holding the
-- same offending type (`weird : Box Int Int`, `alsoWeird : Box Int Unit`) are two.
export
typeInRowSlotMsg : Ty -> String
typeInRowSlotMsg ty =
  "the type `\{ppTy ty}` is written at a row-kinded type-argument position; write an effect row here, such as `<>`, `<Stdout>` or `<IO | e>`"

export
existentialScopeMsg : Option String -> String
existentialScopeMsg name =
  "this pattern opens the existential authority `\{optionOr "?" name}`, which only a `match` arm or a function clause can scope; match on the value, or take it as a clause parameter"

export
orTooManyMsg : Int -> Int -> String
orTooManyMsg n cap =
  "the or-patterns here expand to \{intToString n} alternatives, over the limit of \{intToString cap}; split the pattern into nested matches"

export
discardedValueMsg : String -> String
discardedValueMsg desc =
  "this statement's value (\{desc}) is discarded; only a `Unit` expression may stand alone as a statement"

export
discardedValueFix : Option Loc -> Option (Loc, String)
discardedValueFix (Some (Loc f sl sc _ _)) =
  Some (Loc f sl sc sl sc, "let _ = ")
discardedValueFix None = None

export
fieldNotInAllCtorsMsg : String -> String -> String -> String
fieldNotInAllCtorsMsg fname tname sib =
  "field `\{fname}` is not declared by every constructor of `\{tname}`: `\{sib}` has no `\{fname}`; match on the constructor instead of using `.\{fname}`"

export
fieldPositionDiffersMsg : String ->
  String ->
  (String, Int) ->
  (String, Int) ->
  String
fieldPositionDiffersMsg fname tname (a, i) (b, j) =
  "field `\{fname}` is at different positions in the constructors of `\{tname}`: it is field \{intToString (i + 1)} of `\{a}` but field \{intToString (j + 1)} of `\{b}`; match on the constructor instead of using `.\{fname}`"

-- The two types render under one naming context, so a parameter shared by both
-- prints as the same letter.
export
fieldTypeDiffersMsg : String ->
  String ->
  String ->
  Mono ->
  String ->
  Mono ->
  String
fieldTypeDiffersMsg fname tname a ta b tb =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let sa = ppGo ctx cnt 0 ta
  let sb = ppGo ctx cnt 0 tb
  "field `\{fname}` has different types in the constructors of `\{tname}`: it is `\{sa}` in `\{a}` but `\{sb}` in `\{b}`; match on the constructor instead of using `.\{fname}`"

-- The hint rebuilds the value from the constructor's pattern.  `Con { v | f = e }`
-- is the other spelling, and takes only a `v` an as-pattern bound over a pattern
-- of `Con` (`variantUpdateBaseMsg`).
export
updateMultiCtorMsg : String ->
  String ->
  String ->
  List String ->
  List String ->
  String
updateMultiCtorMsg fn tname rname others ctors =
  let pat = if isEmptyL others then "..." else joinWith ", " others
  let rebuilt = joinWith ", " ("\{fn} = ..." :: others)
  "cannot update field `\{fn}` on `\{tname}`, which has more than one constructor (\{joinWith ", " (map backticked ctors)}); match on the constructor and rebuild the value in its arm, as in `\{rname} { \{pat} } => \{rname} { \{rebuilt} }`"

-- `C { base | … }` whose base is not known to hold a `C`.  [base] is the
-- base's name where it is one.
export
variantUpdateBaseMsg : Option String ->
  String ->
  String ->
  List String ->
  String
variantUpdateBaseMsg base cname tname ctors =
  let listed = joinWith ", " (map backticked ctors)
  match base
    Some x =>
      "cannot update `\{x}` as `\{cname}`: `\{tname}` has more than one constructor (\{listed}), and `\{x}` is not bound by a pattern of `\{cname}`"
    None =>
      "cannot update this value as `\{cname}`: `\{tname}` has more than one constructor (\{listed}), and only a name bound by a pattern of `\{cname}` is known to hold one"

-- [field] is the first field the update assigns.  A pattern binds a plain
-- lower-case name, so a base written with a qualifier, or one that is a
-- constructor, is shown bound as `v`.
export
variantUpdateBaseHelp : Option String -> String -> Option String -> String
variantUpdateBaseHelp base cname field =
  let x = match base
    Some name if bindable (S.chars name) => name
    _ => "v"
  let assigned = match field
    Some f => "\{f} = ..."
    None => "..."
  "match on it and update the name the arm binds, as in `\{x}@(\{cname} { ... }) => \{cname} { \{x} | \{assigned} }`"
  where
    bindable (first :: rest) = isLowerAscii first && not (elem '.' rest)
    bindable [] = False

-- [x] was bound by a pattern of the constructor [other], which the module
-- [declaring] declares.  Two constructors of one spelling are told apart by it.
export
variantUpdateOtherCtorMsg : String -> String -> String -> String -> String
variantUpdateOtherCtorMsg x cname other declaring =
  let which =
    if other == cname then
      "the `\{other}` that module `\{declaring}` declares"
    else
      "`\{other}`"
  "cannot update `\{x}` as `\{cname}`: `\{x}` is bound by a pattern of \{which}"

-- Distinct owner keys keep the owner-list message.  When one key holds two of the
-- declarations, the key alone cannot tell them apart, so each is named by its type
-- and declaring module, sorted so the text does not depend on import-clause order.
--
-- [own] is the module being checked.  The annotation the message shows names a
-- type that module declares when one is a candidate: a record of an imported
-- module can be one this module has no name for.
export
ambiguousFieldDeclsMsg : String ->
  String ->
  List String ->
  List (String, RecordInfo) ->
  String
ambiguousFieldDeclsMsg own fname owners cands =
  let keys = map fst cands
  if listLen (dedup keys) == listLen keys then
    ambiguousFieldExampleMsg fname owners (ownedKeyOr (headL owners) own cands)
  else
    let tys = sortUniqS (map fieldDeclTypeName cands)
    let descrs = sortUniqS (map fieldDeclDescr cands)
    "ambiguous field `.\{fname}`: it is declared by \{joinWith " and by " descrs} and the record type is undetermined; annotate the record, as in `(r : \{headL tys}).\{fname}`"

ownedKeyOr : String -> String -> List (String, RecordInfo) -> String
ownedKeyOr fallback own cands =
  match filter ((_, ri) => recordOwnerModule ri == Some own) cands
    (k, _) :: _ => k
    [] => fallback

fieldDeclTypeName : (String, RecordInfo) -> String
fieldDeclTypeName (k, ri) = optionOr k (headTyconNameMono (recordResultMono ri))

fieldDeclDescr : (String, RecordInfo) -> String
fieldDeclDescr (k, ri) = match recordOwnerModule ri
  Some mid => "`\{fieldDeclTypeName (k, ri)}` from module `\{mid}`"
  None => "`\{fieldDeclTypeName (k, ri)}`"

headL : List String -> String
headL [] = ""
headL (x :: _) = x

-- The field name itself carries no Loc in the AST (`EFieldAccess Expr String
-- (Ref String)` — no per-field span).  The unknown-field check is located at
-- the RECEIVER's own span (the field access names its receiver's span) —
-- verified empirically:
-- `p.aeg` reports receiver span (sc, sc+1) for `p`, `somebody.aeg` reports
-- (sc, sc+8) for somebody.  The field name immediately follows the
-- receiver's end column + the `.`, so its span is computable from the
-- receiver's end column.  Valid for the common single-level `recv.field`
-- access; a chained `a.b.cty` receiver is itself a field access with no own
-- ELoc, so this would misplace the fix there — accepted for now (the
-- common-case gain is worth the narrow miss).
-- The misspelled name's span, from the receiver's end: past the `.`, as long
-- as the name WRITTEN (not the suggestion).  The field name carries no span
-- of its own, so a receiver separated from its `.` by whitespace still
-- mislocates it.
export
fieldFixFrom : Option Loc -> String -> String -> Option (Loc, String)
fieldFixFrom (Some (Loc f _ _ el ec)) written sug =
  Some (Loc f el (ec + 1) el (ec + 1 + stringLength written), sug)
fieldFixFrom None _ _ = None

export
unknownFieldMsg : String -> String -> String
unknownFieldMsg fname rname = "no field `\{fname}` in `\{rname}`"

-- A field read that no record type in scope can answer, whatever the
-- receiver; [receiver] is the receiver's type when it has one.
export
undeclaredFieldMsg : String -> Option String -> String
undeclaredFieldMsg fname receiver =
  let whose = match receiver
    Some ty => " in `\{ty}`"
    None => ""
  "no field `\{fname}`\{whose}: no record type in scope declares a field of that name"

-- A field read on a function, which has no fields.  `m.f`, with `m` a module the
-- file imports names from, reads a field of whatever value is named `m`, such
-- as the prelude's `args` beside the module `args`; the text says how a module's
-- names are reached.
export
fieldOfFunctionMsg : String -> String -> String
fieldOfFunctionMsg fname receiver =
  "no field `\{fname}` in `\{receiver}`: a function has no fields; to compose functions write `f << g` or `g >> f`, and to use a name a module exports, import it (`import m.{\{fname}}`) or qualify it through an alias (`import m as M`, then `M.\{fname}`)"

-- Dot-access (`p.x`) on a value of a type exported abstractly.  A record head
-- over such a type (`Point { x }`) never reaches here: it is a constructor
-- occurrence the import does not bind, refused in resolve.
export
abstractFieldMsg : String -> String -> String
abstractFieldMsg tname fname =
  "`\{tname}` is exported abstractly, so its field `\{fname}` is not accessible; declare it `public export` to expose its fields"

-- TYPECHECK-AUDIT OBS4.
export
patternArityMsg : String -> Int -> Int -> String
patternArityMsg name takes got =
  "constructor `\{name}` takes \{argumentCount takes} but this pattern gives it \{intToString got}"

export
repeatedFieldMsg : String -> String -> String
repeatedFieldMsg fname rname =
  "field `\{fname}` of `\{rname}` is given a value twice; keep one of them"

export
repeatedPatFieldMsg : String -> String -> String
repeatedPatFieldMsg fname rname =
  "field `\{fname}` of `\{rname}` is matched twice; keep one of them"

export
missingFieldMsg : String -> String -> String
missingFieldMsg fname rname = "missing field `\{fname}` in `\{rname}`"

ambiguousFieldExampleMsg : String -> List String -> String -> String
ambiguousFieldExampleMsg fname owners example =
  "ambiguous field `.\{fname}`: it is declared by \{joinAnd (map backticked owners)} and the record type is undetermined; annotate the record, as in `(r : \{example}).\{fname}`"

-- TYPECHECK-AUDIT D1: convert resolve-not-pre-screened error shapes (unknown
-- record / constructor, unbound variable) from uncatchable interpreter panics
-- into accumulated typeErrors + a fresh-var placeholder, so inference continues.
export
unknownRecordMsg : String -> String
unknownRecordMsg name = "unknown record type `" ++ name ++ "`"

export
unknownCtorMsg : String -> String
unknownCtorMsg name = "unknown constructor `" ++ name ++ "`"

export
unboundVarMsg : String -> String
unboundVarMsg name = "unbound variable `" ++ name ++ "`"

export
u64RangeText : String
u64RangeText = "0..18446744073709551615"

export
i64RangeText : String
i64RangeText = "-9223372036854775808..9223372036854775807"

-- A negated wide literal fits only an `I64`, so that is the annotation to suggest.
export
wideAnnotateHelp : String -> Bool -> String
wideAnnotateHelp shown negated =
  let ty = if negated then "I64" else "U64"
  "only a `U64` or an `I64` holds a literal above 2^62; annotate it as `(\{shown} : \{ty})`"

export
bangOnBoolMsg : String
bangOnBoolMsg =
  "`!` dereferences a `Ref` and does not negate a `Bool`; use `not x`"

export
bangOnBoolHelp : String
bangOnBoolHelp =
  "use `not x`; `!x` reads a `Ref` cell, so it needs a `Ref a`, not a `Bool`"

export
contraRowMsg : String -> List Atom -> List Atom -> List Atom -> String
contraRowMsg here le la extras =
  "a function whose parameter admits only <\{renderAtoms la}> is used where one admitting <\{renderAtoms le}> is expected, so a caller could pass an argument performing <\{renderAtoms extras}>; declare that parameter with <\{renderAtoms le}>\{sharedLabelClause here "performed one" extras "admitted one" la}"

-- A lambda stands where the type expected is known and is no function.
-- [names] are its parameters when each of them is a plain name.
export
lambdaWhereValueMsg : Option (List String) -> Int -> String -> String
lambdaWhereValueMsg names count tyName =
  "type mismatch: this lambda takes \{parameterCount count}\{namedParameters names}, but the type expected here is \{tyName}, which is not a function"

parameterCount : Int -> String
parameterCount 1 = "1 parameter"
parameterCount n = "\{intToString n} parameters"

namedParameters : Option (List String) -> String
namedParameters (Some names) = " (\{joinWith ", " (map backticked names)})"
namedParameters None = ""

-- The help of `lambdaWhereValueMsg` when the lambda's first parameter is
-- spelled as a function in scope: `f x => body` was written where the call
-- `f (x => body)` was meant.
export
lambdaCallMeantHelp : String -> List String -> String
lambdaCallMeantHelp f params =
  "`\{f}` is a function in scope, and here it is the lambda's first parameter; to call `\{f}` with a lambda, put the lambda in parentheses: `\{f} (\{joinWith " " params} => ...)`"

-- Chunk C messages (T-NOT-A-FUNCTION): a value of a ground non-function type is
-- being applied.  Base wording names the offending type; the context-aware
-- form names the over-applied callee and its arity.
export
notAFunctionMsg : String -> String
notAFunctionMsg tyName = notAFunctionMsgFor None tyName

export
notAFunctionMsgFor : Option String -> String -> String
notAFunctionMsgFor (Some name) tyName =
  "`\{name}` has type \{tyName} and is not a function; it cannot be applied to an argument"
notAFunctionMsgFor None tyName =
  "this expression has type \{tyName} and is not a function; it cannot be applied to an argument"

-- The help of a value applied to `and` or `or`, the words other languages have
-- for the operators.
export
wordOperatorHint : String -> Option String
wordOperatorHint "and" = Some "`and` is not an operator; write `a && b`"
wordOperatorHint "or" = Some "`or` is not an operator; write `a || b`"
wordOperatorHint _ = None

-- F-dimension actionable-fix hint carried as the `help` of `notAFunctionMsg`
-- (2026-07-04): names the offending value when the spine head is a plain
-- variable, else falls back to a name-free phrasing.  No mechanical `fix` — the
-- caller decides whether to drop the argument or call a different function.
export
notAFunctionHint : Option String -> String
notAFunctionHint (Some name) =
  "`\{name}` is a value, not a function; remove the argument"
notAFunctionHint None = "this is a value, not a function; remove the argument"

export
overAppliedMsg : String -> Int -> Int -> String
overAppliedMsg name takes applied =
  "`\{name}` takes \{argumentCount takes} but is applied to \{intToString applied}"

export
joinedStatementText : String -> Int -> String
joinedStatementText name line =
  "`\{name}` on line \{intToString line} is read as one more argument, since inside brackets a new line begins no statement; end a line with the `=>` of the lambda and indent its body below, or move the statements to a function of their own"

-- A callee name as a message spells it: a generated name is rendered by its role
-- (the write behind `:=` is `setRef`), since the generated name itself is
-- unspellable in source and so names nothing a reader can look up.
export
calleeSpelling : String -> String
calleeSpelling n = if n == setRefName then "setRef" else n

-- The callee as a message names it: backticked when known, else a generic phrase.
calleeLabel : Option String -> String
calleeLabel (Some n) = "`\{n}`"
calleeLabel None = "this function"

export
containerArgMsg : Option String -> String -> String
containerArgMsg fn argTy =
  "\{calleeLabel fn} expects a container such as `List` here but got `\{argTy}`"

-- Actionable-fix help for `containerArgMsg`.  Special-cases `String`
-- (the most common scalar handed to `map`): a String's characters are reachable
-- via `string.toChars`, so name that conversion rather than a generic one.
-- `length` of a string is not a walk over its characters: the `string` module
-- has the function, under the name the prelude's `length` already holds.
export
containerArgHint : Option String -> String -> String
containerArgHint (Some "length") "String" =
  "a string's length is the `string` module's own `length`: write `import string as S`, then `S.length`"
containerArgHint (Some "isEmpty") "String" =
  "a string is empty when it equals `\"\"`, so compare it: `s == \"\"`"
containerArgHint _ "String" = stringCharsHelp
containerArgHint _ "Bytes" =
  "convert the `Bytes` to an `Array` of its bytes with `bytes.toArray` first"
containerArgHint _ argTy = "convert the `\{argTy}` to a `List` first"

-- #894: `containerArgMsg` above hard-codes "a container (like List or Array)",
-- which is right for a genuine container-consuming HOF (`map`, `filter`, …) but
-- actively WRONG for the SAME reframe firing on a `do`-lowered `andThen` call —
-- `x <- b` / a bare statement line inside `do` lowers to `andThen b (...)`
-- (`lowerDo`, `compiler/frontend/desugar.mdk`), so a non-monadic `b` (e.g. `Bool`
-- in a `Result` do-block) hits this same container-vs-scalar detector.  "Pass a
-- List or Array" tells the user to convert their `Bool` into a list, which is
-- not the fix — the fix is `let` instead of `<-`, because the value was never
-- meant to be a container at all.  The concrete monad (`Result`) is NOT yet known
-- here (its tyvar is still free — nothing has pinned it), so this stays honest by
-- naming the shape ("Thenable", `do`'s own vocabulary — see `doRequiresMonadMsg`)
-- rather than guessing a specific type.  Fires ONLY on the exact callee `lowerDo`
-- synthesizes (`isDoLoweredAndThenCallee`, in `typecheck.mdk`) — an explicit user call to
-- `andThen` on a scalar argument, even one textually nested inside a do-bind's
-- own scrutinee, keeps the original List/Array message, which is the right
-- advice there.
export
doBindArgMsg : Bool -> String -> String
doBindArgMsg True argTy =
  "this `defer` block needs a `DeferredThenable` value here, such as `Async`, but got `\{argTy}`"
doBindArgMsg False argTy =
  "this `do` block needs a `Thenable` value here, such as `Option` or `Result`, but got `\{argTy}`"

export
doBindArgHint : Bool -> String -> String
doBindArgHint True "Unit" =
  "in an `Async` block, `liftIO (() => …)` of `async` makes a statement of an action that returns `Unit`; in any `defer` block it can be written `let _ = …`"
doBindArgHint False "Unit" =
  "a `Unit` statement belongs in a plain block, and inside a `do` block it is written `let _ = …`"
doBindArgHint _ argTy = "bind a plain `\{argTy}` with `let` instead of `<-`"

-- The help where no statement of a `do` block is a `Thenable`.
export
plainDoHelp : String
plainDoHelp =
  "no statement of this block is a `Thenable`, and a plain block runs its statements in order: write one, without the `do`"

-- The same container-vs-scalar shape, when the parameter's head variable carries
-- a `Thenable` obligation: the callee wants a Thenable value, not a collection.
export
thenableArgMsg : Option String -> String -> String
thenableArgMsg fn argTy =
  "\{calleeLabel fn} needs a `Thenable` value here, such as an action, `Option` or `Result`, but got `\{argTy}`"

export
thenableArgHint : String -> String
thenableArgHint argTy =
  "pass a `Thenable` value (for example `Some x` or `Ok x`) instead of the plain `\{argTy}`"

-- render a tuple element to source-ish text for the `add 1 2` fix, for the simple
-- literal/var/negation cases; None for anything a full printer would be needed for.
renderCallArg : Expr -> Option String
renderCallArg (ELoc _ e) = renderCallArg e
renderCallArg (EAnnot e _) = renderCallArg e
renderCallArg (ENumLit n _ _) = Some (intToString n)
renderCallArg (EWideLit _ _ _ lx) = Some lx
renderCallArg (ELit (LInt n)) = Some (intToString n)
renderCallArg (ELit (LBool True)) = Some "True"
renderCallArg (ELit (LBool False)) = Some "False"
renderCallArg (ELit (LString s)) = Some ("\"" ++ s ++ "\"")
renderCallArg (ELit (LChar c)) = Some ("'" ++ c ++ "'")
renderCallArg (ELit (LByte n)) = Some (intToString n)
renderCallArg (EVar n) = Some n
renderCallArg (ERef n _) = Some n
renderCallArg (EMethodAt n _ _) = Some n
renderCallArg (EDictAt n _ _) = Some n
renderCallArg (EUnOp "-" e _) = map ("-" ++ _) (renderCallArg e)
renderCallArg (ELit _ | EUnOp _ _ _ | EApp _ _ | ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | EDoOrigin _ _) =
  None

-- all-or-nothing render of every tuple element.
export
renderCallArgs : List Expr -> Option (List String)
renderCallArgs [] = Some []
renderCallArgs (e :: rest) = do
  s <- renderCallArg e
  map (s :: _) (renderCallArgs rest)

-- The non-exhaustive-`match` warning (note the em-dash).  Coverage only; the
-- redundancy pass has its own string, `unreachableArmWarning`.  When the witness
-- algorithm can name the uncovered case (`nonExhaustiveMsg`) the message is
-- specialised to name the scrutinee type + the missing constructor; this
-- generic form is the fallback if no witness is recoverable.
export
nonExhaustiveMatchWarning : String
nonExhaustiveMatchWarning =
  "Warning: the arms of this match overlap in too many ways to check that they cover every value"

-- The warning for a `let` pattern, lambda parameter or `do` bind that can fail.  There is no
-- match to add an arm to, so the help sends the user to a construct that can handle the case.
export
binderNonExhaustiveMsg : Option TabKey -> String -> (String, String)
binderNonExhaustiveMsg ty witness = (
  "Warning: refutable binding pattern\{tyOfMsg ty}: missing `\{witness}`",
  "handle `\{witness}` with a `match` or an `if let` instead of binding the pattern directly",
)

-- ── unreachable / redundant match-arm warning (W-UNREACHABLE-ARM) ──────────
-- An arm is unreachable when an EARLIER *unguarded* arm already covers its pattern
-- (the detection is `patUnreachable` in `frontend.exhaust`; this module holds the
-- text only).  The warning carries the ARM's own loc (its body span) so the caret
-- points at the dead arm, not the match head.
export
unreachableArmWarning : String
unreachableArmWarning =
  "Warning: unreachable match arm; an earlier arm already covers this pattern"

-- An alternative of an or-pattern that earlier arms, or the alternatives before it,
-- already cover (W-UNREACHABLE-ALT).
export
unreachableAltWarning : DeadAlt -> String
unreachableAltWarning (DeadAlt nested k) =
  let which = if nested then "nested or-pattern" else "or-pattern"
  "Warning: unreachable \{which} alternative \{intToString k}; earlier arms or alternatives already cover it"

-- Name the scrutinee type (skip the synthetic tuple type names, which aren't
-- user-facing — the witness pattern already reads as a tuple).
-- Reads the bare NAME out of the key (`tabKeyName`) on purpose: this is
-- witness PROSE, not a lookup, and its text must not change for any program
-- whose diagnostic does not change.
export
tyOfMsg : Option TabKey -> String
tyOfMsg None = ""
tyOfMsg (Some k) =
  let t = tabKeyName k
  if isTupleTyName t then "" else " on `\{t}`"

isTupleTyName : String -> Bool
isTupleTyName t = stringLength t >= 7 && stringSlice 0 7 t == "__tuple"

export
existentialEscapeMsg : Option String -> String
existentialEscapeMsg name =
  "the existential authority `\{optionOr "?" name}` escapes the arm or clause that opened it; consume the value inside it, or return it repacked in its existential constructor"

export
openedGoalMsg : Option String -> String
openedGoalMsg name =
  "this call is at the existential authority `\{optionOr "?" name}`, and which instance it uses is left to the callers of the enclosing binding, which cannot name that authority; fix the types that choose the instance inside the arm or clause that opened it"

-- An equation made after a binding generalized gives an older value a type that names
-- one of the variables it quantifies.
export
closedVariableMsg : Option String -> String
closedVariableMsg name =
  "the type settled here gives a value defined outside the enclosing binding a type that names \{option "a variable" (n => "`\{n}`") name} that binding leaves to its callers, and that value has one type; fix the types of this expression inside the binding, or return the value instead of storing it"

export
partialExistentialUpdateMsg : String -> List String -> String
partialExistentialUpdateMsg rname names =
  "updating `\{rname}` replaces a field under an existential authority binder, but the binder's fields \{quotedNames names} must change together; replace them all, or rebuild the record"

export
existentialFieldReadMsg : String -> String -> String
existentialFieldReadMsg rname fname =
  "the type of field `\{fname}` takes an authority that `\{rname}` hides, and reading a field does not open it; match on the value instead: `\{rname} { \{fname} } => …`"

export
letRecNonFunctionMsg : String -> String
letRecNonFunctionMsg name =
  "`"
    ++ name
    ++ "` is bound by `let rec` but its right-hand side is not a function"

-- [path] runs from the local value through the bindings of its group back to it.
export
localCyclicValueMsg : String -> List String -> List String -> String
localCyclicValueMsg name path others =
  "`\{name}` evaluates itself while it is bound, through `\{joinWith " -> " path}`\{alsoCyclic others}; a local value is computed once, after the bindings it depends on, so it cannot depend on itself. Make it a function, `\{name} () = ...`, or move the recursive reference under a `defer` block or a lambda that computing `\{name}` does not call"

export
ambiguousShadowHelp : String
ambiguousShadowHelp =
  "bring only one of those interfaces into scope by importing the other module without naming its interface, or rename one of the methods"

export
shadowIfaceLabel : IfaceRef -> String
shadowIfaceLabel ir = match ir.irOrigin
  OriginModule m => "`\{ir.irName}` (from `\{m}`)"
  _ => "`\{ir.irName}`"

export
implHeadIndexMsg : String -> String -> String
implHeadIndexMsg head written =
  "impl head `\{head} \{written}` writes an `Authority` index, but an instance is chosen by the type's head and covers every index; write a name in the slot instead of `\{written}`"

export
implHeadQualifierMsg : String -> String
implHeadQualifierMsg written =
  "impl head writes `\{written}`, but an instance is chosen by the type's shape and states no authority: it holds at the unqualified type, where a qualified value is used with its qualifier forgotten; write the type without the qualifier"

-- The message for two impls whose heads are equal up to renaming.  No third impl can rank
-- them, so the advice is to make them disjoint.  For two incomparable heads the remedy is
-- the opposite, to declare the common instance (`cohIncomparableMsg`).
export
cohOverlapMsg : String -> List Mono -> List Mono -> String
cohOverlapMsg iface xs ys = match cohPpPair xs ys
  (s1, s2) =>
    "overlapping impls of \{iface}: \{s1} and \{s2} can match the same type; make them disjoint or wrap one type in a newtype"

-- a program impl α-equal to a prelude impl.  The prelude cannot be edited, so the
-- remedy is the newtype, not disjointness of the program's two impls.
export
cohPreludeOverlapMsg : String -> List Mono -> List Mono -> String
cohPreludeOverlapMsg iface xs ys = match cohPpPair xs ys
  (s1, s2) =>
    "overlapping impls of \{iface}: \{s1} and the prelude's \{s2} can match the same type; the prelude's impl cannot be replaced, so wrap the type in a newtype and implement \{iface} for that"

-- ERROR-QUALITY dim F: the actionable half, carried as structured `help` rather than
-- crammed into the message.  Both remedies are real and the FIRST one is the spec's
-- (§6.1's separating case): a third impl at the pair's common instance is ⊑ both, so
-- every goal matching both has a unique ⊑-minimum again.
-- The second clause is CONDITIONED on closedness, and that is not pedantry: the
-- first draft read "without one, a goal that matches both is rejected as ambiguous",
-- which is FALSE on exactly the shape this warning newly permits.  At a goal still
-- carrying an undetermined type the goal-site reject is gated off (§6.2 T3/T4) and
-- the selector COMMITS to the first-declared impl — `s6-2-t4-open-goal-deferred.mdk`
-- matches both and prints `1` at exit 0.  A reader told "is rejected" draws exactly
-- the wrong inference about the program in front of them.
export
cohIncomparableHelp : String
cohIncomparableHelp =
  "add an impl at the two heads' common instance so it is more specific than both, or make the two heads disjoint"

-- cross-module conflict wording: names the interface and BOTH owning modules.
export
cohCrossModuleMsg : String -> String -> String -> String
cohCrossModuleMsg iface mid1 mid2 =
  "conflicting `impl \{iface}`: defined in both `\{mid2}` and `\{mid1}`"

-- two incomparable heads in modules that do not import each other.  The remedy is
-- in the message because the hard channel carries no `help`.  Importing one module
-- from the other puts both impls in one scope, where a goal matching both is
-- reported at the goal, and the impl at the common instance is legal there.
export
cohUnrelatedMsg : String -> List Mono -> List Mono -> String -> String -> String
cohUnrelatedMsg iface xs ys mid1 mid2 = match cohPpPair xs ys
  (s1, s2) =>
    "overlapping impls of \{iface} (defined in `\{mid2}` and `\{mid1}`): neither \{s1} nor \{s2} is more specific than the other, and neither module imports the other, so each would pick its own impl for a type both match; import one module from the other and add an impl at the two heads' common instance there, or make the two heads disjoint"

export
superContextUndeclaredMsg : String ->
  Bool ->
  String ->
  String ->
  String ->
  String
superContextUndeclaredMsg subject derived superGoal pred predBare
  | derived =
    "`\{subject}` (derived) must provide its superinterface `\{superGoal}`, whose instance requires `\{pred}`, which the derived impl does not declare; a `deriving` clause takes no `requires`, so write the impl by hand with `requires \{predBare}`"
  | otherwise =
    "`\{subject}` must provide its superinterface `\{superGoal}`, whose instance requires `\{pred}`, which the impl does not declare; add `requires \{predBare}` to the impl"

export
superContextNoImplMsg : String -> Bool -> String -> String -> String -> String
superContextNoImplMsg subject derived superGoal pred predBare
  | derived =
    "`\{subject}` (derived) must provide its superinterface `\{superGoal}`, whose instance requires `\{pred}`, and no impl provides it; add `impl \{predBare}`, and write the derived impl by hand if its `requires` must change"
  | otherwise =
    "`\{subject}` must provide its superinterface `\{superGoal}`, whose instance requires `\{pred}`, and no impl provides it; add `impl \{predBare}`"

export
missingImplMethodMsg : String -> List Ty -> List String -> String
missingImplMethodMsg iface tys methods =
  let (noun, them) = match methods
    [method] => ("method", "`\{method}`")
    _ => ("methods", "them")
  "`impl \{iface} \{joinWith " " (map ppTyAtom tys)}` is missing the \{noun} \{quotedNames methods}; define \{them} in the impl"

export
ordinalSentinelMsg : String
ordinalSentinelMsg =
  "internal error: this module was checked with an unknown module ordinal, so the checks that read what is in scope for a module (written-type kinds, graded impl heads, coherence, interface cycles, phantom methods, superinterface existence) cannot say what is in scope here. This is a compiler bug, not a problem with this program — please report it. Those checks may be incomplete"

-- e.g. ["A", "B", "A"] → "cyclic superinterface: A requires B requires A"
export
cyclicSuperIfaceMsg : List String -> String
cyclicSuperIfaceMsg path =
  "cyclic superinterface: " ++ joinWith " requires " (map backticked path)

-- #1155: names the GOAL and every competing impl head, not just the interface, so the
-- reader can find the impls that collided (ERROR-QUALITY §1: "in the user's
-- vocabulary", "actionable"). The goal's monos render through ONE shared naming
-- context so a variable in two argument positions prints as the same letter, matching
-- `cohOverlapMsg`'s declaration-time conflict rendering.
--
-- Wording is arity-neutral: three mutually incomparable impls are constructible
-- (`C (T Int b c)` / `C (T a Int c)` / `C (T a b Int)`), so every count-bearing word is
-- derived from `listLen heads`, never hardcoded to two.
--
-- The remedy clause suggests annotation rather than editing, because a competing impl
-- may be prelude or imported code the reader does not own.  [heads] are the competing
-- impls' heads.
export
ambiguousOverlapMsg : String -> List Mono -> List (List Ty) -> String
ambiguousOverlapMsg iface goals heads =
  "ambiguous instance for `\{iface}`: the goal `\{iface} \{ppPredArgsShared goals}` matches \{joinAnd (map (headLabel iface) heads)}, and \{noMinimumClause (listLen heads)}; make them disjoint, or annotate this expression with a type only one of them matches"

-- "neither is more specific than the other" reads better than the general form at the
-- overwhelmingly common arity, and presupposes exactly two, so it is gated on two.
noMinimumClause : Int -> String
noMinimumClause n
  | n == 2 = "neither is more specific than the other"
  | otherwise = "none of them is more specific than all the others"

-- "A", "A and B", "A, B and C" — `joinWith " and "` gives "A and B and C" at n>=3.
joinAnd : List String -> String
joinAnd [] = ""
joinAnd [x] = x
joinAnd [x, y] = "\{x} and \{y}"
joinAnd (x :: rest) = "\{x}, \{joinAnd rest}"

headLabel : String -> List Ty -> String
headLabel iface tys = "`impl \{iface} \{joinWith " " (map ppHeadArg tys)}`"

-- An impl head's argument as an impl writes it, a row or a context parenthesized.
ppHeadArg : Ty -> String
ppHeadArg (t@(TyEffect _ _ _ | TyConstrained _ _)) = "(\{ppTy t})"
ppHeadArg t = ppTyAtom t

export
ambiguousImplMsg : String -> String
ambiguousImplMsg iface = ambiguousAmongMsg iface []

ambiguousAmongMsg : String -> List (List Ty) -> String
ambiguousAmongMsg iface heads =
  "ambiguous instance for `\{iface}`: the type here does not determine \{whichImpl iface heads}; add a type annotation"

-- The impls the goal could mean, named while they are few enough to read.
whichImpl : String -> List (List Ty) -> String
whichImpl iface heads = match map (headLabel iface) heads
  [a, b] => "whether \{a} or \{b} applies"
  [a, b, c] => "which of \{a}, \{b} and \{c} applies"
  _ => "which impl applies"

-- `ambiguousAmongMsg` for a goal that is more than one bare variable: [goal] is
-- the constraint as a signature writes it (`Debug (Result String a)`) and
-- [open] the variables in it that nothing fixes.
ambiguousGoalMsg : String -> List String -> String -> String
ambiguousGoalMsg goal open which =
  let named = joinAnd (map (v => "`\{v}`") open)
  "ambiguous instance for `\{goal}`: nothing here fixes \{named}, so the type does not determine \{which}; add a type annotation"

-- A goal that is one bare variable reads as `ambiguousAmongMsg`; one whose type
-- holds an open variable inside a larger type (`Result String a`) names that
-- type and the variables in it that nothing fixes.  [heads] are the impls it could
-- mean.
export
boundaryAmbiguityMsg : String ->
  List Mono ->
  List Int ->
  List (List Ty) ->
  String
boundaryAmbiguityMsg iface args ids heads
  | isEmptyL ids || not (anyList (a => not (isUnboundTvar a)) args) =
    ambiguousAmongMsg iface heads
  | otherwise =
    let ctx = Ref noTypeNames
    let cnt = Ref 0
    let shown = map (ppGo ctx cnt 3) args
    let open = dedup (filterMap (i => typeNameOf i ctx.value) ids)
    ambiguousGoalMsg
      (joinWith " " (iface :: shown))
      open
      (whichImpl iface heads)

-- The goal is rendered with each declared variable under its declared name.  A goal
-- that also holds a variable of the body's ([hasOpen], rendered `_` by the caller) is
-- one no written context can state, so only the type is offered.
export
sigVarGoalMsg : DeclaringBinder ->
  List (String, Ty, List (String, Mono)) ->
  List Int ->
  String ->
  Bool ->
  List Mono ->
  String
sigVarGoalMsg binder sigTvMaps sigVarIds iface hasOpen args =
  let owners = flatMap (sigVarOwner sigTvMaps) (dedupI sigVarIds)
  let named = map snd owners
  let pred =
    "\{iface} \{joinWith " " (ppEach (Ref (typeNamesOf named)) (Ref 0) 3 args)}"
  let vars = joinWith " and " (map (owner => "`\{snd (snd owner)}`") owners)
  let orContext = if hasOpen then "" else " or add `\{pred} =>`"
  match binder
    DeclaredBySignature | DeclaredByMethod _ _ =>
      let member = match owners
        (m, _) :: _ => m
        [] => ""
      "the body of `\{member}` requires `\{pred}`, which its signature does not declare and which only a specific \{vars} satisfies; write that type in the signature\{orContext}"
    DeclaredByAnnotation _ =>
      let written = match sigTvMaps
        (_, ty, _) :: _ => ppTy ty
        [] => ""
      "this expression requires `\{pred}`, which its annotation `\{written}` does not declare and which only a specific \{vars} satisfies; write that type in the annotation\{orContext}"

-- (member, (id, declared name)) for the signature in [sigTvMaps] that declares [id].
sigVarOwner : List (String, Ty, List (String, Mono)) ->
  Int ->
  List (String, (Int, String))
sigVarOwner [] _ = []
sigVarOwner ((m, _, tvs) :: rest) id = match findTvName id tvs
  Some n => [(m, (id, n))]
  None => sigVarOwner rest id

export
methodBodySubject : MethodBodyKind -> String -> String -> String
methodBodySubject (ImplBody _) iface mname = implSubject iface mname
methodBodySubject DefaultBody iface mname = defaultSubject iface mname

export
methodBodyLaunderMsg : MethodBodyKind -> String -> String -> List Atom -> String
methodBodyLaunderMsg (ImplBody _) iface mname escaping =
  effectLaunderMsg iface mname escaping
methodBodyLaunderMsg DefaultBody iface mname escaping =
  defaultEffectLaunderMsg (defaultSubject iface mname) escaping

effectLaunderMsg : String -> String -> List Atom -> String
effectLaunderMsg iface mname escaping =
  "effect laundering in impl of `\{mname}` for `\{iface}`: the body performs <\{renderAtoms escaping}>, which no argument sources and the method's row does not declare; declare <\{renderAtoms escaping}> in the method's row, or perform it through an argument"

export
aliasesHeadRowMsg : String -> Ty -> String
aliasesHeadRowMsg subject mty =
  "\{subject} identifies a method effect variable with the instance head's own effect-row parameter, which the declared type `\{ppTy mty}` keeps distinct; keep the method's effect variable independent of the head's"

implSubject : String -> String -> String
implSubject iface mname = "impl of `\{mname}` for `\{iface}`"

defaultSubject : String -> String -> String
defaultSubject iface mname = "default body of `\{mname}` in `\{iface}`"

export
-- Of the variables a body narrows, the types' names come first, then the rows'.
narrowsImplHeadMsg : String -> (List String, List String) -> String -> String
narrowsImplHeadMsg subject (types, rows) head =
  let narrowed = types ++ rows
  let (kind, instance) = match (types, rows)
    (_, []) => ("type ", "type")
    ([], _) => ("effect ", "effect row")
    _ => ("", "type and effect row")
  let place = if listLen narrowed == 1 then "its" else "their"
  "\{subject} fixes the instance-head \{kind}\{tyVarNoun narrowed} \{quotedNames narrowed}, but the impl is declared for every \{instance} in \{place} place; narrow the head to `\{head}`, or make the body parametric in \{quotedNames narrowed}"

export
indexEagerMsg : String -> String -> String
indexEagerMsg subject evar =
  "\{subject} performs the effect variable <\{evar}> at call time, but the signature charges <\{evar}> only in a result index, `f \{evar} ...`; defer it under the container's own <\{evar}> thunk, or charge the method's arrow, `-> <\{evar}> ...`"

tyVarNoun : List String -> String
tyVarNoun [_] = "variable"
tyVarNoun _ = "variables"

export
pinsTyvarMsg : String -> Ty -> List String -> String
pinsTyvarMsg subject mty pinned =
  "\{subject} pins the method's quantified type \{tyVarNoun pinned} \{quotedNames pinned}, which the declared type `\{ppTy mty}` leaves to the caller; make the body parametric in \{quotedNames pinned}"

-- A predicate over a binder's variables that its written context does not give.
export
uncoveredGoalMsg : DeclaringBinder ->
  List (String, Ty, List (String, Mono)) ->
  String ->
  List Mono ->
  String
uncoveredGoalMsg binder varMaps iface args =
  let owners =
    flatMap (sigVarOwner varMaps) (dedupI (flatMap monoUnboundIds args))
  let rendered = ppEach (Ref (typeNamesOf (map snd owners))) (Ref 0) 3 args
  let pred = joinWith " " (iface :: rendered)
  match binder
    DeclaredBySignature =>
      let member = match owners
        (m, _) :: _ => m
        [] => ""
      match lowerTypeNote rendered
        "" =>
          "the body of `\{member}` requires `\{pred}`, which its signature does not declare; add `\{pred} =>`"
        note =>
          "the body of `\{member}` requires `\{pred}`, which its signature does not declare\{note}"
    DeclaredByAnnotation _ =>
      let written = match varMaps
        (_, ty, _) :: _ => ppTy ty
        [] => ""
      match lowerTypeNote rendered
        "" =>
          "this expression requires `\{pred}`, which its annotation `\{written}` does not declare; add `\{pred} =>`"
        note =>
          "this expression requires `\{pred}`, which its annotation `\{written}` does not declare\{note}"
    DeclaredByMethod subject mty => match (map normalize args, rendered)
      ([TVar _], [vname]) =>
        "\{subject} requires `\{iface}` on the method's quantified type variable `\{vname}`, which the declared type `\{ppTy mty}` does not; add `\{pred} =>` to the method's signature"
      _ =>
        "\{subject} requires `\{pred}`, which the declared type `\{ppTy mty}` does not; add `\{pred} =>` to the method's signature"

-- A goal over an index that nothing fixes, where the written context states its interface
-- at the goal's types more than once: [vectors] are two of those predicates.
export
undecidedGoalMsg : DeclaringBinder ->
  List (String, Ty, List (String, Mono)) ->
  String ->
  List (List Mono) ->
  String
undecidedGoalMsg binder varMaps iface vectors =
  let owners =
    flatMap
      (sigVarOwner varMaps)
      (dedupI (flatMap (flatMap monoUnboundIds) vectors))
  let subject = match (binder, owners)
    (DeclaredByAnnotation _, _) => "this expression"
    (DeclaredByMethod subject _, _) => subject
    (DeclaredBySignature, (member, _) :: _) => "the body of `\{member}`"
    (DeclaredBySignature, []) => "the body"
  undecidedPredicateMsg subject (map snd owners) iface vectors

export
undecidedPredicateMsg : String ->
  List (Int, String) ->
  String ->
  List (List Mono) ->
  String
undecidedPredicateMsg subject named iface vectors =
  let names = Ref (typeNamesOf named)
  let fresh = Ref 0
  let rendered args = joinWith " " (iface :: ppEach names fresh 3 args)
  "\{subject} can be answered by \{joinWith " and by " (map (v => "`\{rendered v}`") vectors)}, which differ only in an effect row or an authority, and nothing here says which one is meant; state only one of them, or give the value a type that writes that row or authority out"

export
undeclaredImplPrerequisiteMsg : String -> String -> String -> String
undeclaredImplPrerequisiteMsg subject oiface vname =
  "\{subject} requires `\{oiface}` on the instance-head type variable `\{vname}`, which the impl does not declare; add `requires \{oiface} \{vname}` to the impl"

export
implGoalFixesHeadMsg : String -> String -> List String -> String
implGoalFixesHeadMsg subject pred fixed =
  "\{subject} requires `\{pred}`, which fixes the instance-head type \{tyVarNoun fixed} \{quotedNames fixed}; make the body parametric in \{quotedNames fixed}"

export
undeclaredImplPredicateMsg : String -> String -> String
undeclaredImplPredicateMsg subject pred =
  "\{subject} requires `\{pred}` on the instance head's type variables, which the impl does not declare; add `requires \{pred}` to the impl"

export
collapsesTyvarsMsg : String -> Ty -> String
collapsesTyvarsMsg subject mty =
  "\{subject} identifies quantified type variables that the declared type `\{ppTy mty}` keeps distinct; keep them independent in the body"

defaultEffectLaunderMsg : String -> List Atom -> String
defaultEffectLaunderMsg subject escaping =
  "\{subject} launders an effect: the body performs <\{renderAtoms escaping}>, which no argument sources and the method's row does not declare; declare <\{renderAtoms escaping}> in the method's row, or perform it through an argument"

export
collapsesEffvarsMsg : String -> Ty -> String
collapsesEffvarsMsg subject mty =
  "\{subject} identifies effect variables that the declared type `\{ppTy mty}` keeps distinct; keep the body's effects on the variable the signature declares at each position"

export
effVarLaunderMsg : String -> String -> List Atom -> String
effVarLaunderMsg subject evar escaping =
  "\{subject} launders an effect: the body performs <\{renderAtoms escaping}> inside the effect variable <\{evar}> at a position whose declared row does not include it; declare <\{renderAtoms escaping}> at that position, or perform it through an argument"

-- #797: [tail] renders alongside the atoms so an argument-carried open row —
-- the one shape that still reaches this message with a tail — reports the row
-- that was actually written (`<e>`, `<Stdout | e>`) instead of the false `<>`.
-- A closed row passes no tail at all and renders exactly as before.
export
effectEscapeMsg : String ->
  String ->
  List Atom ->
  List String ->
  List Atom ->
  String
effectEscapeMsg here name declared tail extras =
  "`\{name}` performs <\{renderAtoms extras}> but its signature allows only \{renderDeclaredRow declared tail}; add <\{renderAtoms extras}> to the declared row\{sharedLabelClause here "performed one" extras "allowed one" declared}"

-- The `help:` line of an effect that a binding performs beyond the closed
-- row of its own signature.  [passed] is the row variable its arguments
-- carry, which the written row must keep open for an argument the body runs.
-- [indexed] is the type the signature returns where that type holds a row of its own,
-- by its head and the row: labels written there are performed by running the value
-- returned, not by the call that makes it.
export
signatureRowHelp : String ->
  String ->
  List Atom ->
  List Atom ->
  Option String ->
  Option (String, String) ->
  String
signatureRowHelp _ name [] extras None (Some (head, row)) =
  "`\{name}`'s signature declares no effects before its result: `\{row}` is what running the `\{head}` performs, and `<\{renderAtoms (atomsAsWritten extras)}>` is performed while making it; write `<\{renderAtoms (atomsAsWritten extras)}>` before the result type, or \{insideText head}, or leave the signature off"
signatureRowHelp _ name [] extras None None =
  "`\{name}`'s signature declares no effects; write `<\{renderAtoms (atomsAsWritten extras)}>` before its result type, or leave the signature off"
signatureRowHelp _ name [] extras (Some row) _ =
  "`\{name}`'s signature declares no effects; write `<\{renderAtoms (atomsAsWritten extras)} | \{row}>` before its result type, `| \{row}` for what an argument it runs performs, or leave the signature off"
signatureRowHelp here name declared extras _ _ =
  match sharedLabel extras declared
    Some (_, y) =>
      "`\{atomLabel y}` in `\{name}`'s signature is the one from \{labelOriginPhrase here y}; leave the signature off, or move `\{name}` to a module where `\{atomLabel y}` is the performed one"
    None =>
      "`\{name}`'s signature declares <\{renderAtoms declared}>, and a signature names every effect its body performs"

-- How to perform an effect as part of the value returned, a [head].
insideText : String -> String
insideText "Async" =
  "make the call a step of the `Async`, as in `liftIO (_ => ...)`"
insideText head = "make the call inside the `\{head}`"

-- What to do when a body performs the whole of a label that [declared] bounds: the
-- value a call was given is one whose bound its type does not carry.
export
unknownValueClause : List Atom -> List Atom -> String
unknownValueClause extras declared =
  let whole = filterList (authIsTop << atomAuth) extras
  let bounded =
    find
      (y =>
        not (authIsTop (atomAuth y)) && any (x => atomKey x == atomKey y) whole)
      declared
  match bounded
    Some y if any isStarPattern (optionOr [] (authConsts (atomAuth y))) =>
      "; `\{renderAtoms [y]}` holds every text but the empty one, so write `\{atomLabel y}` with no parameter for a value of no known authority"
    Some y =>
      let atom = renderAtoms [y]
      let example =
        if S.contains ", " atom then
          ""
        else
          ", as in `name : String @(\{atom})`"
      "; a bound is kept only where the value is known: write it as a literal in the call, or sign the name that holds it\{example}"
    None => ""

-- The `help:` line of a fault in what a row writes for a module's label that
-- has the spelling [name] of one of the language's own.
export
hostLabelHiddenHelp : String -> String
hostLabelHiddenHelp name =
  "the language's own `\{name}` can be written only in a module that neither declares nor imports another `\{name}`"

export
renderDeclaredRow : List Atom -> List String -> String
renderDeclaredRow declared [] = "<\{renderAtoms declared}>"
renderDeclaredRow [] tails = "<\{joinWith " | " tails}>"
renderDeclaredRow declared tails =
  "<\{renderAtoms declared} | \{joinWith " | " tails}>"

-- [evaluated] is the reference the body evaluates where its form is a value's.
export
sigOverExpansiveMsg : String -> Ty -> Option String -> String
sigOverExpansiveMsg name ty evaluated =
  let why = match evaluated
    Some ref =>
      ": `\{ref}` is evaluated once, at the instance its type selects, and every use of `\{name}` shares the result"
    None => ""
  "the signature of `\{name}` is polymorphic (`\{ppTy ty}`) but its body is not a value, so it cannot be generalized\{why}; give `\{name}` a parameter or declare a monomorphic type"

-- [name]'s signature writes a context and declares no variable.
export
contextOverExpansiveMsg : String -> Ty -> String
contextOverExpansiveMsg name ty =
  "the signature of `\{name}` writes a context (`\{ppTy ty}`), so each use passes it a dictionary, but its body is not a value and is evaluated once; leave the context out of the signature or give `\{name}` a parameter"

export
mainContextMsg : Ty -> String
mainContextMsg ty =
  "the signature of `main` writes a context (`\{ppTy ty}`), but nothing passes `main` a dictionary; leave the context out of the signature"

export
sigTooGeneralMsg : String -> Ty -> String
sigTooGeneralMsg name ty =
  "the signature of `\{name}` is more general than its body: `\{ppTy ty}` claims type variables that inference makes the same type"

export
groundedSigVarMsg : String -> String -> String -> String
groundedSigVarMsg vname name actual = match lowerTypeNote [vname]
  "" =>
    "type variable `\{vname}` in the signature of `\{name}` must remain universal, but the body requires `\{actual}`; write that type in the signature or make the body work for every `\{vname}`"
  note =>
    "type variable `\{vname}` in the signature of `\{name}` must remain universal, but the body requires `\{actual}`\{note}"

export
siblingSharedSigVarMsg : String -> String -> String -> String
siblingSharedSigVarMsg vname name sibling =
  "type variable `\{vname}` in the signature of `\{name}` must remain universal, but the zero-argument sibling `\{sibling}` shares it and is evaluated once; give `\{sibling}` a parameter or declare its monomorphic type"

export
escapedSigVarsMsg : String -> List String -> String
escapedSigVarsMsg name escaped =
  "the signature of `\{name}` leaves \{quotedNames escaped} to its caller, but \{escapedRemedy escaped}"

export
escapedMethodVarsMsg : String -> Ty -> List String -> String
escapedMethodVarsMsg subject mty escaped =
  "the declared type `\{ppTy mty}` leaves \{quotedNames escaped} to its caller, but the \{subject} does not: \{escapedRemedy escaped}"

export
escapedHeadVarsMsg : String -> List String -> String
escapedHeadVarsMsg iface escaped =
  "this `\{iface}` impl is declared for every \{quotedNames escaped}, but \{escapedRemedy escaped}"

escapedRemedy : List String -> String
escapedRemedy escaped =
  "its body passes \{quotedNames escaped} to a value that is evaluated once and has one type for the whole program; give that value a parameter, or write the one type here"

export
boxedLitPatMsg : String -> String -> String
boxedLitPatMsg tag lit =
  "the literal pattern `\{lit}` cannot match \{if isI64Head tag then "an" else "a"} `\{tag}`; compare in a guard instead"

export
boxedLitPatHelp : String -> String
boxedLitPatHelp lit = "compare in a guard instead: `x if x == \{lit}`"

export
annotationRowMsg : Ty -> String
annotationRowMsg ty =
  "the row of `\{ppTy ty}` bounds nothing here: a row bounds the calls of a function, and the annotated expression is not one; write the row on the signature of the function around it, or annotate a function and call it"

export
annotTooGeneralMsg : Ty -> String
annotTooGeneralMsg ty =
  "type annotation `"
    ++ ppTy ty
    ++ "` is more polymorphic than the expression: a type variable in it is a specific type, or two of its variables are the same type"

-- wording mirrors `cohCrossModuleMsg`'s shape — name the thing, then name BOTH owners —
-- without reusing its sentence, which is about a conflicting `impl` and would misname
-- this cause.
export
ambigReexportMsg : String -> String -> List String -> String
ambigReexportMsg n depId mids =
  "ambiguous `\{n}` imported from `\{depId}`: defined in both \{joinAnd (map backticked mids)}"

export
ambigReexportHelp : String -> String -> List String -> String
ambigReexportHelp n depId mids =
  "`\{depId}` re-exports more than one `\{n}`; import the definition you mean directly, as in `import \{firstMid mids}.{\{n}}`"

-- A use of alias key [k] bound to [n] declarations of the modules [mids]
-- (SHADOW-SEMANTICS L10(b)).  The remedy depends on each declaring module's own
-- surface, which `check` reads, so the message points there.
export
ambiguousAliasUseMsg : String -> Int -> List String -> String
ambiguousAliasUseMsg k n mids =
  let through = match splitOnChar '.' k
    [a, _] => " through the alias `\{a}`"
    _ => ""
  "ambiguous occurrence: `\{k}` is bound\{through} to \{intToString n} declarations, in \{joinAnd (map backticked mids)}, and this use does not pick one; import the one you mean from its declaring module under a member alias instead"

firstMid : List String -> String
firstMid (m :: _) = m
firstMid [] = "<module>"

export
locGoalKey : Option Loc -> String
locGoalKey None = ""
locGoalKey (Some (Loc file sl sc el ec)) =
  "\{file}:\{intToString sl}:\{intToString sc}:\{intToString el}:\{intToString ec}"

allDigits : String -> Bool
allDigits n = stringLength n > 0 && allDigitsFrom (stringToChars n) 0

allDigitsFrom : Array Char -> Int -> Bool
allDigitsFrom cs i
  | i >= arrayLength cs = True
  | otherwise =
    let c = arrayGetUnsafe i cs
    c >= '0' && c <= '9' && allDigitsFrom cs (i + 1)

export
backticked : String -> String
backticked s = "`\{s}`"

-- Chunk C: recover the ultimate callee name of an application spine (the
-- leftmost head), stripping transparent wrappers.  `None` when the head is not
-- a plain variable (so no name to blame in an over-application message).
export
appSpineName : Expr -> Option String
appSpineName (ELoc _ e) = appSpineName e
appSpineName (EDoOrigin _ e) = appSpineName e
appSpineName (EAnnot e _) = appSpineName e
appSpineName (EApp f _) = appSpineName f
appSpineName (EVar n) = Some n
appSpineName (ERef n _) = Some n
appSpineName (EVarAt n _) = Some n
-- #2705: every driver marks now, so a callee can arrive as the marked occurrence
-- shape; it still has the name a message wants.
appSpineName (EMethodAt n _ _) = Some n
appSpineName (EDictAt n _ _) = Some n
appSpineName _ = None

-- The ordinal of the zero-based position [i].
export
ordinalWord : Int -> String
ordinalWord 0 = "first"
ordinalWord 1 = "second"
ordinalWord 2 = "third"
ordinalWord 3 = "fourth"
ordinalWord 4 = "fifth"
ordinalWord i = "\{intToString (i + 1)}th"

-- #1952: a MULTI-ARGUMENT goal names its arguments at ARGUMENT precedence, so
-- `Conv (Wrap a) Int` no longer prints as `Conv for Wrap a Int` — which reads as a
-- three-argument predicate and cannot be matched against the impl heads printed beside
-- it.  The length gate is the whole disambiguation and is not a hedge: with exactly
-- ONE argument the entire remainder of the message IS that argument, so there is nothing
-- to mis-group, and `ppMonosShared` is kept there so every existing single-argument
-- reject (`No impl of Eq for List Int`) renders byte-identically.  This message is prose,
-- not source — `renderConstraintCtx` is the surface that owes parens unconditionally.
-- A goal that is one open variable has no impl only when the interface has none, and a
-- letter for it would read as a type the program names.  An impl is chosen by a type's
-- shape, so the types print without their qualifiers, except where two arguments differ
-- in nothing else: a head that writes one type for both is refused for that difference.
export
noImplFoundMsg : String -> List Mono -> String
noImplFoundMsg iface [arg]
  | isUnboundTvar arg = "no impl of \{iface} for any type"
  | otherwise = "no impl of \{iface} for \{ppMonosShared [unqualified arg]}"
noImplFoundMsg iface args =
  let plain = map unqualified args
  let distinct ts = listLen (dedup (map ppMono ts))
  let shown = if distinct plain == distinct args then plain else args
  "no impl of \{iface} for \{ppPredArgsShared shown}"

-- Roadmap #18a: only a DERIVABLE interface may be suggested via `deriving`.  A
-- `deriving <iface>` for anything outside that set is silently DROPPED by desugar's
-- `deriveImpls` (its `deriveForData`/`deriveForNewtype` return None), so the old
-- unconditional "add 'deriving X'" sent the user down a dead end for every other
-- interface — including the `Semigroup` reject `a ++ b` now raises, and the
-- pre-existing user-interface case (`No impl of Printable for Foo`).  For those the
-- only real fix is to write the impl, so that is all we advise.
--
-- [iface] is the name the impl is written with, once its module has the import
-- [needed].  [homes] are the modules that may declare the impl, empty when the module being
-- checked may.
export
noImplAdvice : String -> Option String -> String -> Int -> List String -> String
noImplAdvice iface needed n applied homes
  | derivableIface iface = "add `deriving (\{iface})` to `\{n}` or \{written}"
  | otherwise = match needed
    Some line => "add `\{line}` and \{written}"
    None => written
  where
    place =
      if isEmptyL homes then
        ""
      else
        " in \{joinWith " or " (map backticked homes)}"
    written = "write `impl \{iface} \{implHeadText n applied}`\{place}"

-- [other] is a second interface that declares [method], which the type implements.
export
otherIfaceNote : String -> List Mono -> String -> String
otherIfaceNote other args method =
  "`\{ppPredArgsShared args}` implements `\{other}`, a different interface that also declares `\{method}`"

-- The type [n] has no impl of [iface], one of the prelude's sequencing interfaces,
-- but one of its deferred counterpart, whose operations have names of their own.
export
deferredTwinAdvice : String -> String -> String
deferredTwinAdvice iface n =
  "`\{n}` implements `Deferred\{iface}`, not `\{iface}`: \{deferredSpelling iface}"

deferredSpelling : String -> String
deferredSpelling "Thenable" =
  "write a `defer` block for `do`, and `deferThen` for `andThen`"
deferredSpelling "Applicative" =
  "write `deferPure` for `pure`, and `deferAp` for `ap`"
deferredSpelling _ = "write `deferMap` for `map`"

-- The help for a goal whose impl is in the stdlib module [home], which the module
-- being checked does not import.
export
noImplImportAdvice : String -> String -> String -> String
noImplImportAdvice iface n home =
  "import `\{home}`, which declares `impl \{iface} \{n}`"

-- How many arguments the head of [t] is applied to.
export
appliedArgs : Mono -> Int
appliedArgs t = match normalize t
  TApp a _ => 1 + appliedArgs a
  TQual a _ => appliedArgs a
  _ => 0

-- The head an `impl` for the type [n] is written with, for a goal that has
-- [n] applied to [applied] arguments: an impl head takes a variable for each,
-- and the bare name is the head only of a goal at the constructor itself
-- (`Mappable Option`).
implHeadText : String -> Int -> String
implHeadText n applied
  | applied <= 0 = n
  | otherwise = "(\{n} \{joinWith " " (take applied missingArgNames)})"

-- The interfaces desugar.mdk can actually synthesize an impl for (deriveForData /
-- deriveForNewtype).  `Generic` is data-only; the other four cover both.
export
derivableIface : String -> Bool
derivableIface iface =
  contains iface ["Eq", "Ord", "Debug", "Display", "Generic"]

-- The prelude's tuple impls (`stdlib/core.mdk`) are written for two to
-- [tupleImplArity] elements, for these interfaces.
export
tupleImplArity : Int
tupleImplArity = 5

export
tupleImplIface : String -> Bool
tupleImplIface iface =
  contains iface ["Eq", "Ord", "Debug", "Display", "Hashable", "Arbitrary"]

export
tupleImplLimitHint : String -> Int -> String
tupleImplLimitHint iface n =
  "the prelude's `\{iface}` impls for tuples stop at \{intToString tupleImplArity} elements and this tuple has \{intToString n}; keep the values in a record with `deriving (\{iface})`, or nest a tuple"

quotedNames : List String -> String
quotedNames names = joinWith ", " (map (n => "`" ++ n ++ "`") names)

export
locKey : Option Loc -> String
locKey None = ""
locKey (Some (Loc file line col _ _)) =
  "\{file}:\{intToString line}:\{intToString col}"

-- Is the second span inside the first, or the same one?
export
locWithin : Loc -> Loc -> Bool
locWithin (Loc outerFile l1 c1 l2 c2) (Loc file la ca lb cb) =
  (l1 < la || l1 == la && c1 <= ca)
    && (lb < l2 || lb == l2 && cb <= c2)
    && outerFile == file

-- Spans with different keys differ.
export
startKey : Loc -> Int
startKey (Loc _ line col _ _) = line * 65536 + col

-- Membership key for "this message at this span".  A located diagnostic is a
-- duplicate only of the same text at the same span, so two sites with identical
-- text each report; an unlocated one folds on text alone.
export
msgAtKey : String -> Option Loc -> String
msgAtKey msg at = "\{msg}\t@@\t\{locKey at}"

-- Diagnostic text with every renamed local binder (`f$m$d$3$lb`) shown as written.
export
writtenNames : String -> String
writtenNames text = match splitOnChar '$' text
  [only] => only
  parts => dropRenameSuffixes parts

dropRenameSuffixes : List String -> String
dropRenameSuffixes [] = ""
dropRenameSuffixes [a] = a
dropRenameSuffixes (a :: _ :: _ :: n :: lb :: more)
  | allDigits n && startsWith "lb" lb =
    a ++ dropRenameSuffixes (stringSlice 2 (stringLength lb) lb :: more)
dropRenameSuffixes (a :: rest) = "\{a}$\{dropRenameSuffixes rest}"

-- A diagnostic as the user reads it: binder names as written.
export
writtenDiag : TcDiag -> TcDiag
writtenDiag (TcDiag code sev loc msg help fix behind) =
  TcDiag code sev loc (writtenNames msg) (map writtenNames help) fix behind

export
findTupleCand : String ->
  List (Mono, String, Option (Loc, String)) ->
  Option (String, Option (Loc, String))
findTupleCand key cands =
  findMap
    ((res, help, fix) =>
      if ppMono (normalize res) == key then Some (help, fix) else None)
    cands

-- prepend an optional finding, as a diagnostic (code, severity, help), to a TcDiag list.
prependFinding : DiagCode ->
  Int ->
  Option String ->
  Option CohFinding ->
  List TcDiag ->
  List TcDiag
prependFinding _ _ _ None ds = ds
prependFinding code sev help (Some found) ds =
  writtenDiag (TcDiag code sev found.cfAt found.cfMessage help None TcAlone)
    :: ds

-- prepend the global coherence conflict, when there is one, to a module's errors.
export
prependConflict : Option CohFinding -> List TcDiag -> List TcDiag
prependConflict = prependFinding TConflictingImpl 1 None

-- prepend the incomparable-impls warning, when there is one, to a module's warnings.
export
prependIncomparable : Option CohFinding -> List TcDiag -> List TcDiag
prependIncomparable =
  prependFinding WIncomparableImpls 2 (Some cohIncomparableHelp)

export
isIncomparable : TcDiag -> Bool
isIncomparable d = tcCode d == WIncomparableImpls

-- [found] when it is in the module [mid].
export
foundIn : String -> Option CohFinding -> Option CohFinding
foundIn mid (Some found)
  | found.cfModule == mid = Some found
foundIn _ _ = None

-- the diagnostics of [ds] other than ambiguous-instance errors.
export
dropAmbiguity : List TcDiag -> List TcDiag
dropAmbiguity = filterList (d => tcCode d /= TAmbiguousInstance)

export
topLevelEffectMsg : String -> String -> String
topLevelEffectMsg name row =
  "top-level value `\{name}` performs \{row} when it is initialised; a top-level value is initialised once at startup and must have an empty effect row. Make it a function, `\{name} () = ...`, and call `\{name} ()` where it is read"

-- [shown] is the binding's type with a `_` at each part left open, [owner] the value those
-- parts belong to.
export
openExportMsg : String -> String -> String -> String
openExportMsg name shown owner =
  let whose =
    if owner == name then "" else ", which belongs to the value `\{owner}`"
  "exported binding `\{name}` has the type `\{shown}`, and nothing in this module determines the part shown as `_`\{whose}; an importing module cannot determine it"

-- [shown] is the type of the value [owner] when the message does not show it.  A type with
-- an open part is no signature to write, so it is never put as one.  [isFunction] when the
-- value has a function type, which a parameter generalizes.
export
openExportHelp : String -> Option String -> Bool -> String
openExportHelp owner shown isFunction =
  let typed = option "" (t => ", whose type here is `\{t}`,") shown
  let parameter =
    if isFunction then
      ". If `\{owner}` should work at every type, give it a parameter instead"
    else
      ""
  "give `\{owner}`\{typed} a type signature that says what stands at each `_`\{parameter}"

-- [path] runs from the value through the nodes its initialiser evaluates back to the value,
-- an impl node spelled `impl I T`.
export
cyclicValueMsg : String -> List String -> List String -> String
cyclicValueMsg name path others =
  "top-level value `\{name}` evaluates itself while it is initialised, through `\{joinWith " -> " path}`\{alsoCyclic others}; a top-level value is initialised once, in dependency order, so it cannot depend on itself"

-- [others] are the values that evaluate themselves through the same cycle.
alsoCyclic : List String -> String
alsoCyclic [] = ""
alsoCyclic [other] = ", and so does `\{other}`"
alsoCyclic others = ", and so do \{quotedNames others}"

parserHead : HeadKey
parserHead = headKeyOfCon (OriginModule "parser") "ParserE"

-- How [name], of type [ty] when that is known, can refer to itself.  A parser made a
-- function would run without end, so it is told the library's own combinator.
export
cyclicValueHelp : String -> Option Mono -> String
cyclicValueHelp name ty
  | andThen ty headTyconMono == Some parserHead =
    "a grammar that refers to itself is built with `recursive` of `parser`: write `\{name} = recursive grammar`, and `grammar \{name} = ...` with the rules that refer to `\{name}` in its `where`"
  | otherwise =
    "make it a function, `\{name} () = ...`, or move the recursive reference under a `defer` block or a lambda that initialisation does not call"

-- [head] is the impl's argument types as written; [homes] are the modules that may declare
-- it, empty where the drive carries no module identity (a flat probe with the prelude
-- inlined).
export
orphanImplMsg : String -> String -> List String -> String
orphanImplMsg iface head homes =
  let named = if isEmptyL homes then "" else " (\{quotedNames homes})"
  "impl of `\{iface}` for `\{head}` is an orphan: this module declares neither the interface nor a type in the head. Declare it in the module of `\{iface}` or of one of the head's types\{named}, or wrap the type in a local `data`"

-- The help a diagnostic carries for [help].  A caller with nothing to add
-- passes `""`, and every `Some` is rendered as a `help:` line.
export
helpText : String -> Option String
helpText "" = None
helpText help = Some help

-- Two diagnostics with one message and different help are two defects (two
-- calls of different functions clash the same way), so a help-bearing diagnostic is
-- identified by its message together with its help.
export
helpedKey : String -> Option String -> String
helpedKey msg None = msg
helpedKey msg (Some help) = "\{msg}\t+help\t\{help}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Kind" true) (mem "RecordInfo" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "DeclaringBinder" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "cohPpPair" false) (mem "dedupI" false) (mem "findTvName" false) (mem "monoUnboundIds" false) (mem "firstIdConflict" false) (mem "headIdConflict" false) (mem "HeadClash" true) (mem "headMonoNode" false) (mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "isPreludeOrigin" false) (mem "recordOwnerModule" false) (mem "recordResultMono" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "MethodBodyKind" true))))
(DUse false (UseGroup ("types" "tc_impl_match") ((mem "CohFinding" true))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "labelIn" false) (mem "qualifyTypes" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isPreludeSpelling" false) (mem "authTermsSurface" false) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "Expr" true) (mem "isI64Head" false) (mem "KindAnn" true) (mem "kindAnnSource" false) (mem "Lit" true) (mem "Loc" true) (mem "patternMark" false) (mem "qualifierSource" false) (mem "TabKey" true) (mem "tabKeyName" false) (mem "Ty" true) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "DeadAlt" true))))
(DUse false (UseGroup ("types" "repr") ((mem "TypeNames" false) (mem "noTypeNames" false) (mem "typeNameOf" false) (mem "typeNamesOf" false) (mem "normalize" false) (mem "IfaceRef" true) (mem "Mono" true) (mem "ppAuthority" false) (mem "ppConName" false) (mem "ppEach" false) (mem "ppEffArgFmt" false) (mem "ppEffInsideTy" false) (mem "ppEffAtomTy" false) (mem "ppEffvarName" false) (mem "ppGo" false) (mem "ppMono" false) (mem "ppMonoIn" false) (mem "ppMonosShared" false) (mem "ppPredArgsShared" false) (mem "ppTy" false) (mem "ppTyAtom" false) (mem "tupleHeadTagTc" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" false) (mem "headKeyOfCon" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "findMap" false) (mem "last" false) (mem "take" false))))
(DUse false (UseGroup ("char") ((mem "isLowerAscii" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "trimLeft" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true) (mem "RowLeak" false) (mem "tcCode" false))))
(DUse false (UseGroup ("support" "foreign_names") ((mem "lowerTypeHelp" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "dedupBy" false) (mem "escStr" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false) (mem "setRefName" false) (mem "sortUniqS" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomsAsWritten" false) (mem "originPhrase" false) (mem "originPhraseIn" false) (mem "Atom" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomLabel" false) (mem "atomLabelOf" false) (mem "effLabelName" false) (mem "effLabelOrigin" false) (mem "Effvar" true) (mem "entriesText" false) (mem "renderAtoms" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authConsts" false) (mem "authIsTop" false) (mem "authNorm" false) (mem "authvarName" false) (mem "Authority" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "PathRefusal" true) (mem "drender" false) (mem "dsub" false) (mem "isStarPattern" false) (mem "isSubTop" false) (mem "pathRefusal" false) (mem "orderKey" false) (mem "retagParam" false))))
(DTypeSig true "effectInclusionMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "effectInclusionMsg" ((PVar "name") (PVar "escaping") (PList (PVar "required") (PVar "allowed"))) (EIf (EApp (EVar "isNonEmptyL") (EVar "escaping")) (EBlock (DoLet false false (PVar "labels") (EApp (EVar "renderAtoms") (EVar "escaping"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` performs <"))) (EApp (EVar "$core.display") (EVar "labels"))) (ELit (LString "> on a caller-chosen row "))) (EApp (EVar "$core.display") (EApp (EVar "rowText") (EVar "allowed")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declareRemedy") (EVar "labels")) (EVar "allowed")))) (ELit (LString ", or perform it through an argument"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` runs the caller-chosen row "))) (EApp (EVar "$core.display") (EApp (EVar "rowText") (EVar "required")))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EApp (EVar "rowText") (EVar "allowed")))) (ELit (LString " is allowed; declare it on the arrow that runs it, `-> "))) (EApp (EVar "$core.display") (EApp (EVar "rowText") (EVar "required")))) (ELit (LString " ...`")))))
(DFunDef false "effectInclusionMsg" ((PVar "name") PWild (PVar "rows")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot prove effect row inclusion in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "rows")))) (ELit (LString ""))))
(DTypeSig true "storedFunctionHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "storedFunctionHelp" ((PVar "name")) (EMatch (EApp (EVar "sequencingIfaceOf") (EVar "name")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "iface")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a type that stores a function to run later takes the function's row as a parameter, as in `data Later (e : Effect) a = Later (Unit -> <e> a)`, and implements `Deferred")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` instead of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`"))))))
(DTypeSig false "sequencingIfaceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "sequencingIfaceOf" ((PLit (LString "map"))) (EApp (EVar "Some") (ELit (LString "Mappable"))))
(DFunDef false "sequencingIfaceOf" ((PLit (LString "ap"))) (EApp (EVar "Some") (ELit (LString "Applicative"))))
(DFunDef false "sequencingIfaceOf" ((PLit (LString "andThen"))) (EApp (EVar "Some") (ELit (LString "Thenable"))))
(DFunDef false "sequencingIfaceOf" (PWild) (EVar "None"))
(DTypeSig false "rowText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowText" ((PVar "s")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "<"))) (EVar "s") (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ">")))))
(DTypeSig false "declareRemedy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "declareRemedy" ((PVar "labels") (PVar "allowed")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "allowed")) (ELit (LString "<"))) (EBinOp "++" (EBinOp "++" (ELit (LString "declare <")) (EApp (EVar "$core.display") (EVar "labels"))) (ELit (LString "> in that row"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "declare it, `<")) (EApp (EVar "$core.display") (EVar "labels"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "allowed"))) (ELit (LString ">`")))))
(DTypeSig true "patternIndexMsg" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "patternIndexMsg" ((PVar "term")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "term"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "a pattern-ranging `Authority L*` index is equated with ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ", which is not a pattern; write a pattern there, a text that ends in `*`"))))))
(DTypeSig true "renderFlatRow" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "String")))
(DFunDef false "renderFlatRow" ((PVar "f")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoExpr (EApp (EApp (EVar "ppEffArgFmt") (EApp (EVar "renderAtomsOrEmpty") (EApp (EVar "fst") (EVar "f")))) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "ppEffvarName") (EVar "ctx")) (EVar "m")))) (EApp (EVar "snd") (EVar "f"))))))))
(DTypeSig false "renderAtomsOrEmpty" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "renderAtomsOrEmpty" ((PList)) (ELit (LString "")))
(DFunDef false "renderAtomsOrEmpty" ((PVar "ls")) (EApp (EVar "renderAtoms") (EVar "ls")))
(DTypeSig true "joinMismatchMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinMismatchMsg" ((PVar "a") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect rows ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " cannot be made equal: each carries an effect variable the other has no room for; keep the method's effect variables distinct, or join them in the result index, `f (e | e2) b`"))))
(DTypeSig true "closedJoinMismatchMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "closedJoinMismatchMsg" ((PVar "open") (PVar "closed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect rows ")) (EApp (EVar "$core.display") (EVar "open"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "closed"))) (ELit (LString " cannot be made equal: "))) (EApp (EVar "$core.display") (EVar "closed"))) (ELit (LString " is closed, so it has no room for the effect variable of "))) (EApp (EVar "$core.display") (EVar "open"))) (ELit (LString "; write the open row in the type of the function that makes it, as a signature or, for a local function, as an annotation on its lambda, `f = ((x => ...) : A -> F "))) (EApp (EVar "$core.display") (EVar "open"))) (ELit (LString " B)`"))))
(DTypeSig true "pastRootHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pastRootHelp" ((PVar "advice")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString "; or widen the declared row to the label bare"))))
(DTypeSig true "unreadResultNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unreadResultNote" ((PVar "f") (PVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "what the local function `")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` returns is not read, so it keeps no bound; write it as a lambda where it is used, or as a top-level function that takes `"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "` and returns a `String @"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "`"))))
(DTypeSig true "selfCallNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "selfCallNote" ((PVar "f") (PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` is a local function that calls itself with another `"))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "`, and the calls a local function makes to itself share one; write `"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` as a top-level function with the same signature"))))
(DTypeSig true "rowLeakMsg" (TyFun (TyCon "RowLeak") (TyCon "String")))
(DFunDef false "rowLeakMsg" ((PVar "leak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "performs <")) (EApp (EVar "$core.display") (EApp (EVar "entriesText") (EFieldAccess (EVar "leak") "rlPerformed")))) (ELit (LString "> where only <"))) (EApp (EVar "$core.display") (EApp (EVar "entriesText") (EFieldAccess (EVar "leak") "rlAllowed")))) (ELit (LString "> is allowed"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "leak") "rlWhy"))) (ELit (LString ""))))
(DTypeSig true "indexRowMismatchMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "indexRowMismatchMsg" ((PVar "here") (PVar "l1") (PVar "l2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect index mismatch: <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l1")))) (ELit (LString "> vs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l2")))) (ELit (LString ">; an effect row in a type argument is invariant, so write the same row on both sides or use a row variable, "))) (EApp (EVar "$core.display") (EApp (EVar "openRowHint") (EVar "l1")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "one"))) (EVar "l1")) (ELit (LString "other"))) (EVar "l2")))) (ELit (LString ""))))
(DTypeSig false "openRowHint" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "openRowHint" ((PList)) (ELit (LString "`e`")))
(DFunDef false "openRowHint" ((PVar "atoms")) (EBinOp "++" (EBinOp "++" (ELit (LString "`<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "atoms")))) (ELit (LString " | e>`"))))
(DTypeSig true "closedRowMismatchMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "closedRowMismatchMsg" ((PVar "here") (PVar "l1") (PVar "l2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect rows <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l1")))) (ELit (LString "> and <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l2")))) (ELit (LString "> cannot be made equal: the two values must have one type, and this position neither widens nor narrows a row; write the same row on both sides"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "one"))) (EVar "l1")) (ELit (LString "other"))) (EVar "l2")))) (ELit (LString ""))))
(DTypeSig true "patternDomainMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "patternDomainMsg" ((PVar "written") (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` ranges over patterns, but `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` is not a `Prefix` domain and has none; drop the `*`"))))
(DTypeSig true "qualifierShapeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifierShapeMsg" ((PVar "n") (PVar "shape")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` ranges over "))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString ""))))
(DTypeSig true "phantomExportMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "phantomExportMsg" ((PVar "tyName") (PVar "ctor") (PVar "p") (PCon "True")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "constructor `")) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString "` of public type `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "` names its authority parameter `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` only inside a join, which carries none of its terms, so another module could invent an authority; export `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "` abstractly with `export data`, or give `"))) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString "` a field that carries `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` alone"))))
(DFunDef false "phantomExportMsg" ((PVar "tyName") (PVar "ctor") (PVar "p") (PCon "False")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "constructor `")) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString "` of public type `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "` carries its authority parameter `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` in no field, so another module could invent an authority; export `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "` abstractly with `export data`, or give `"))) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString "` a field that carries `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "`"))))
(DTypeSig true "authorityParamAsRowMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "authorityParamAsRowMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` declares `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` as an authority, but a field uses it as an effect row; write a different variable for the row"))))
(DTypeSig true "authorityParamAsTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "authorityParamAsTypeMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` declares `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` as an authority, but a field uses it as a type; write a different variable for the type"))))
(DTypeSig true "ifaceParamAuthorityKindMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceParamAuthorityKindMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` declares `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` as an authority, but an interface parameter is a type or a graded constructor; index a data type with `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Authority L)` and implement the interface for it"))))
(DTypeSig true "unannotatedRowParamMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unannotatedRowParamMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is used as an effect row, but its head does not declare it one; declare the head as `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect) ...`"))))
(DTypeSig true "typeParamAsRowMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typeParamAsRowMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Type)` but is used as an effect row; declare it `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect)`"))))
(DTypeSig true "mixedVariableMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mixedVariableMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is written both as an effect row and as a type; a variable has one kind, so give the row or the type another name"))))
(DTypeSig true "effectParamAsTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "effectParamAsTypeMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect)` but is used as an ordinary type; drop the annotation, or move `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` into an effect position such as `Unit -> <"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "> a`"))))
(DTypeSig true "effectArrowOnDataHeadMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "KindAnn") (TyCon "String")))))
(DFunDef false "effectArrowOnDataHeadMsg" ((PVar "name") (PVar "p") (PVar "k")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared with kind `"))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString "`, but an arrow kind containing `Effect` is allowed on interface heads only; declare it `Effect` or an Effect-free kind"))))
(DTypeSig true "ifaceSlotDeclaredTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "KindAnn") (TyCon "String")))))
(DFunDef false "ifaceSlotDeclaredTypeMsg" ((PVar "name") (PVar "p") (PVar "k")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString ")`, but a method uses one of its `Type` slots as an effect row; declare that slot `Effect`"))))
(DTypeSig true "ifaceParamEffectKindMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceParamEffectKindMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect)`, but an interface parameter is a type constructor; write `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect -> Type -> Type)` for an effect-indexed constructor"))))
(DTypeSig true "unannotatedGradedParamMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))))
(DFunDef false "unannotatedGradedParamMsg" ((PVar "name") (PVar "p") (PVar "inferred")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is used as an effect-indexed constructor, but its head does not declare it one; declare the head as `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "inferred")))) (ELit (LString ") ...`"))))
(DTypeSig true "requiresKindMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "requiresKindMsg" ((PVar "name") (PVar "sh")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` requires `"))) (EApp (EVar "$core.display") (EVar "sh"))) (ELit (LString "` at a parameter whose kind differs from `"))) (EApp (EVar "$core.display") (EVar "sh"))) (ELit (LString "`'s own, and there is no coercion between `Type` and `Effect`; declare both heads at the same kind"))))
(DTypeSig true "argAtomsMsgFor" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))))
(DFunDef false "argAtomsMsgFor" ((PCon "Some" (PVar "iface")) (PVar "mname") (PVar "v") (PVar "esc")) (EApp (EApp (EApp (EApp (EVar "argAtomsUncoveredMsg") (EVar "iface")) (EVar "mname")) (EVar "v")) (EVar "esc")))
(DFunDef false "argAtomsMsgFor" ((PCon "None") (PVar "fname") (PVar "v") (PVar "esc")) (EApp (EApp (EApp (EVar "argAtomsUncoveredFnMsg") (EVar "fname")) (EVar "v")) (EVar "esc")))
(DTypeSig false "argAtomsUncoveredFnMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "argAtomsUncoveredFnMsg" ((PVar "fname") (PVar "v") (PVar "esc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect variable <")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> in function `"))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` carries <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "esc")))) (ELit (LString "> at an argument position, but a row carrying <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> does not include it; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "esc")))) (ELit (LString "> at every row where <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> appears"))))
(DTypeSig true "argOnlyEffVarMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "argOnlyEffVarMsg" ((PVar "iface") (PVar "mname") (PVar "v")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "argument-only effect variable <")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> in method `"))) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: it rides an argument but appears in none of the method's own effect rows; thread it through the method's row, `-> <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> ...`"))))
(DTypeSig false "argAtomsUncoveredMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))))
(DFunDef false "argAtomsUncoveredMsg" ((PVar "iface") (PVar "mname") (PVar "v") (PVar "esc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect variable <")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> in method `"))) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` carries <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "esc")))) (ELit (LString "> at an argument position, but a method row carrying <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> does not include it; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "esc")))) (ELit (LString "> at every row where <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> appears"))))
(DTypeSig false "renderEffTailVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderEffTailVars" ((PVar "vs")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ">"))))) (EVar "vs"))))
(DTypeSig true "authorityWholeLabelMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "authorityWholeLabelMsg" ((PVar "fn") (PVar "order")) (EBlock (DoLet false false (PVar "within") (EIf (EBinOp "==" (EVar "fn") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "in `")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "`, "))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: ")) (EApp (EVar "$core.display") (EVar "within"))) (ELit (LString "the authority of this value is a text one not known here, and a text says nothing where a "))) (EApp (EVar "$core.display") (EVar "order"))) (ELit (LString " is compared: the "))) (EApp (EVar "$core.display") (EVar "order"))) (ELit (LString " authority it gives is the whole label"))))))
(DTypeSig true "authorityWholeLabelCause" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))
(DFunDef false "authorityWholeLabelCause" ((PVar "fn") (PVar "order") (PVar "at")) (EBlock (DoLet false false (PVar "place") (EMatch (EVar "at") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " at line ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (DoLet false false (PVar "reads") (EIf (EBinOp "==" (EVar "fn") (ELit (LString ""))) (ELit (LString "a text authority not known where it is used is read")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "` reads a text authority not known where it is used"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "reads"))) (ELit (LString " as a whole "))) (EApp (EVar "$core.display") (EVar "order"))) (ELit (LString " label"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "; if this row comes from there, "))) (EApp (EVar "$core.display") (EApp (EVar "authorityWholeLabelHelp") (EVar "order")))) (ELit (LString ""))))))
(DTypeSig true "authorityWholeLabelHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "authorityWholeLabelHelp" ((PVar "order")) (EBlock (DoLet false false (PVar "example") (EIf (EBinOp "==" (EVar "order") (ELit (LString "program"))) (ELit (LString "git")) (ELit (LString "dir/*")))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "a bound is kept by annotating the value (`(v : String @\"")) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString "\")`), by writing it in place of the variable where a signature names the authority, or by indexing the value's type by the label it is used at"))))))
(DTypeSig true "authorityUnheldMsg" (TyFun (TyCon "String") (TyFun (TyCon "PathRefusal") (TyCon "String"))))
(DFunDef false "authorityUnheldMsg" ((PVar "fn") (PVar "why")) (EBlock (DoLet false false (PVar "within") (EIf (EBinOp "==" (EVar "fn") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "in `")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "`, "))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: ")) (EApp (EVar "$core.display") (EVar "within"))) (ELit (LString "no pattern holds this text where a path is compared, since "))) (EApp (EVar "$core.display") (EApp (EVar "textRefusalText") (EVar "why")))) (ELit (LString ": the authority it gives is the whole label"))))))
(DTypeSig true "authorityUnheldCause" (TyFun (TyCon "String") (TyFun (TyCon "PathRefusal") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))
(DFunDef false "authorityUnheldCause" ((PVar "fn") (PVar "why") (PVar "at")) (EBlock (DoLet false false (PVar "place") (EMatch (EVar "at") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " at line ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (DoLet false false (PVar "passes") (EIf (EBinOp "==" (EVar "fn") (ELit (LString ""))) (ELit (LString "a text is passed")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "` passes a text"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "passes"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " that no pattern holds where a path is compared, since "))) (EApp (EVar "$core.display") (EApp (EVar "textRefusalText") (EVar "why")))) (ELit (LString "; if this row comes from there, "))) (EApp (EVar "$core.display") (EApp (EVar "authorityUnheldHelp") (EVar "why")))) (ELit (LString ""))))))
(DTypeSig true "authorityUnheldHelp" (TyFun (TyCon "PathRefusal") (TyCon "String")))
(DFunDef false "authorityUnheldHelp" ((PCon "ClimbsOut")) (ELit (LString "write the text without the `..`")))
(DFunDef false "authorityUnheldHelp" ((PCon "FinalDots" (PVar "dots"))) (EIf (EBinOp "==" (EVar "dots") (ELit (LString ".."))) (ELit (LString "write the text without the `..`")) (ELit (LString "end the text with a `/`"))))
(DFunDef false "authorityUnheldHelp" ((PCon "NoSeparator")) (ELit (LString "begin what is appended to the directory with a `/`")))
(DTypeSig true "effectUndeterminedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "effectUndeterminedMsg" ((PVar "iface") (PVar "mname") (PVar "vars")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "under-determined effect variable ")) (EApp (EVar "$core.display") (EApp (EVar "renderEffTailVars") (EVar "vars")))) (ELit (LString " in method `"))) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: it appears only in the return type, pinned by no argument; use a concrete row such as `<Stdout>`, or thread it through a callback `a -> <e> b`"))))
(DTypeSig true "kindName" (TyFun (TyCon "Kind") (TyCon "String")))
(DFunDef false "kindName" ((PCon "KType")) (ELit (LString "Type")))
(DFunDef false "kindName" ((PCon "KRow")) (ELit (LString "Effect")))
(DFunDef false "kindName" ((PCon "KAuth" (PVar "l") (PVar "pat"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Authority ")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "patternMark") (EVar "pat")))) (ELit (LString ""))))
(DFunDef false "kindName" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "kindDomainName") (EVar "d")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "r")))) (ELit (LString ""))))
(DTypeSig false "kindDomainName" (TyFun (TyCon "Kind") (TyCon "String")))
(DFunDef false "kindDomainName" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EApp (EApp (EVar "KArrow") (EVar "d")) (EVar "r"))))) (ELit (LString ")"))))
(DFunDef false "kindDomainName" ((PVar "k")) (EApp (EVar "kindName") (EVar "k")))
(DTypeSig true "writtenKindArityMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "writtenKindArityMsg" ((PVar "written") (PVar "expected") (PVar "nArgs") (PVar "taken")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "written")))) (ELit (LString "` expects "))) (EApp (EVar "$core.display") (EApp (EVar "countTypeArguments") (EVar "expected")))) (ELit (LString ", got "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nArgs")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "writtenKindArityFix") (EApp (EVar "ppConName") (EVar "written"))) (EVar "expected")) (EVar "nArgs")) (EBinOp "::" (EVar "written") (EVar "taken"))))) (ELit (LString ""))))
(DTypeSig false "countTypeArguments" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "countTypeArguments" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " type "))) (EApp (EVar "$core.display") (EApp (EVar "argumentNoun") (EVar "n")))) (ELit (LString ""))))
(DTypeSig false "writtenKindArityFix" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "writtenKindArityFix" ((PVar "written") (PVar "expected") (PVar "nArgs") (PVar "taken")) (ELetGroup ((lgb "fresh" (clause () (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "taken"))))) (EVar "missingArgNames"))))) (EIf (EBinOp ">" (EVar "nArgs") (EVar "expected")) (EBinOp "++" (EBinOp "++" (ELit (LString "remove the extra ")) (EApp (EVar "$core.display") (EApp (EVar "argumentNoun") (EBinOp "-" (EVar "nArgs") (EVar "expected"))))) (ELit (LString ""))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "nArgs") (ELit (LInt 0))) (EBinOp ">=" (EApp (EVar "listLen") (EVar "fresh")) (EVar "expected"))) (EApp (EApp (EVar "startsWith") (ELit (LString "("))) (EVar "written"))) (EBinOp "++" (EBinOp "++" (ELit (LString "write `(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "expected")) (EVar "fresh"))))) (ELit (LString ")`"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "nArgs") (ELit (LInt 0))) (EBinOp ">=" (EApp (EVar "listLen") (EVar "fresh")) (EVar "expected"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "write `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "take") (EVar "expected")) (EVar "fresh"))))) (ELit (LString "`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "supply the missing ")) (EApp (EVar "$core.display") (EApp (EVar "argumentNoun") (EBinOp "-" (EVar "expected") (EVar "nArgs"))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "missingArgNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "missingArgNames" () (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "g")) (ELit (LString "h")) (ELit (LString "k")) (ELit (LString "m")) (ELit (LString "n")) (ELit (LString "p"))))
(DTypeSig true "writtenKindMismatchMsg" (TyFun (TyCon "String") (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "String")))))
(DFunDef false "writtenKindMismatchMsg" ((PVar "written") (PVar "got") (PVar "want")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` has kind `"))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "got")))) (ELit (LString "`, but a type of kind `"))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "want")))) (ELit (LString "` is expected here; write a type of that kind"))))
(DTypeSig true "renderKindArrow" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))
(DFunDef false "renderKindArrow" ((PVar "ks")) (EApp (EApp (EVar "joinWith") (ELit (LString " -> "))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "kindDomainName")) (EVar "ks")) (EListLit (ELit (LString "Type"))))))
(DTypeSig true "implKindMismatchMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))))))
(DFunDef false "implKindMismatchMsg" ((PVar "iface") (PVar "ctor") (PVar "nApplied") (PVar "want") (PVar "got")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "instance head has the wrong kind for interface `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: its type parameter "))) (EApp (EVar "$core.display") (EApp (EVar "indexedKindClause") (EVar "want")))) (ELit (LString ", but "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "implHeadKindClause") (EVar "ctor")) (EVar "nApplied")) (EVar "got")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "implKindMismatchFix") (EVar "iface")) (EVar "ctor")) (EVar "nApplied")) (EVar "want")))) (ELit (LString ""))))
(DTypeSig false "indexedKindClause" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))
(DFunDef false "indexedKindClause" ((PVar "want")) (EIf (EApp (EVar "takesRow") (EVar "want")) (EBinOp "++" (EBinOp "++" (ELit (LString "is graded, kind `")) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "want")))) (ELit (LString "`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "has kind `")) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "want")))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "takesRow" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool")))
(DFunDef false "takesRow" ((PVar "want")) (ELetGroup ((lgb "isRow" (clause ((PCon "KRow")) (EVar "True")) (clause ((POr (PCon "KType") (PCon "KAuth" PWild PWild) (PCon "KArrow" PWild PWild))) (EVar "False")))) (EApp (EApp (EVar "any") (EVar "isRow")) (EVar "want"))))
(DTypeSig false "argumentNoun" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "argumentNoun" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "argument")) (ELit (LString "arguments"))))
(DTypeSig false "implHeadKindClause" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))))
(DFunDef false "implHeadKindClause" ((PVar "ctor") (PVar "nApplied") (PVar "got")) (EIf (EBinOp "<=" (EVar "nApplied") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "` has kind `"))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "got")))) (ELit (LString "`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this head applies ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nApplied")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "argumentNoun") (EVar "nApplied")))) (ELit (LString " to `"))) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "`, leaving kind `"))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "got")))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "implKindMismatchFix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String"))))))
(DFunDef false "implKindMismatchFix" ((PVar "iface") (PVar "ctor") (PVar "nApplied") (PVar "want")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "nApplied") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "takesRow") (EVar "want")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "an instance covers every index, so write `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "` with no arguments"))) (EIf (EApp (EVar "not") (EApp (EVar "takesRow") (EVar "want"))) (ELit (LString "use a type whose parameters have the interface's kinds as the head")) (EIf (EBinOp ">" (EVar "nApplied") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a graded interface binds the whole row-indexed family, so write `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "` with no arguments"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "give `")) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "` a parameter used in an effect position at each `Row` slot, such as a field `Unit -> <e> a`, or implement a non-graded interface for it"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "implTupleHeadKindMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))))
(DFunDef false "implTupleHeadKindMsg" ((PVar "iface") (PVar "n") (PVar "want")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "instance head `")) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EApp (EVar "tupleHeadTagTc") (EVar "n"))))) (ELit (LString "` has the wrong kind for interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: its type parameter "))) (EApp (EVar "$core.display") (EApp (EVar "indexedKindClause") (EVar "want")))) (ELit (LString ", but a tuple is kind `Type`; "))) (EApp (EVar "$core.display") (EIf (EApp (EVar "takesRow") (EVar "want")) (ELit (LString "implement a non-graded interface for it, or use a row-indexed data type as the head")) (ELit (LString "use a type whose parameters have the interface's kinds as the head"))))) (ELit (LString ""))))
(DTypeSig true "boundOffTextMsg" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "String"))))
(DFunDef false "boundOffTextMsg" ((PVar "ty") (PVar "ps")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the bound `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ps")))) (ELit (LString "` is written on `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "`, and only a `String` lies within a bound"))))
(DTypeSig true "boundOffTextHelp" (TyFun (TyApp (TyCon "Option") (TyCon "Ty")) (TyCon "String")))
(DFunDef false "boundOffTextHelp" ((PCon "Some" (PVar "moved"))) (EBinOp "++" (EBinOp "++" (ELit (LString "write the bound on the text, as `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "moved")))) (ELit (LString "`"))))
(DFunDef false "boundOffTextHelp" ((PCon "None")) (ELit (LString "write the bound on a `String`, or drop it")))
(DTypeSig true "binderDomainTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "binderDomainTypeMsg" ((PVar "n") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "named argument `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has type `"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "` but is written with a domain, and only a `String` argument has an authority; give `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` the type `String` or drop the domain"))))
(DTypeSig true "binderTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "binderTypeMsg" ((PVar "n") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "named argument `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has type `"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "`, but an effect atom names it as an authority, and only a `String` argument can be one; give `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` the type `String` or write the label bare"))))
(DTypeSig true "binderDomainMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binderDomainMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "authority `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used at labels from different domains, and one authority has one domain; name a second binder for the other label"))))
(DTypeSig true "binderOrderMsg" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "binderOrderMsg" ((PVar "n") (PTuple (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "authority `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used at a label that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "a")))) (ELit (LString " and at one that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "b")))) (ELit (LString ", and one pattern admits different strings in each; name a second binder for the other label"))))
(DTypeSig false "orderWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "orderWord" ((PLit (LString "path"))) (ELit (LString "paths")))
(DFunDef false "orderWord" ((PLit (LString "program"))) (ELit (LString "program names")))
(DFunDef false "orderWord" ((PLit (LString "axes"))) (ELit (LString "axis by axis")))
(DFunDef false "orderWord" (PWild) (ELit (LString "text")))
(DTypeSig true "stickyDiagsInPushOrder" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))
(DFunDef false "stickyDiagsInPushOrder" ((PVar "diags")) (EApp (EApp (EVar "dedupBy") (EVar "tcDiagGoalKey")) (EApp (EVar "reverseL") (EVar "diags"))))
(DTypeSig true "tcDiagGoalKey" (TyFun (TyTuple (TyCon "String") (TyCon "TcDiag")) (TyCon "String")))
(DFunDef false "tcDiagGoalKey" ((PTuple (PVar "mid") (PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "msg") PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "locGoalKey") (EVar "loc")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))
(DTypeSig true "authorityIndexMsg" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "authorityIndexMsg" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "sa") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "a"))) (DoLet false false (PVar "sb") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "b"))) (DoLet false false (PTuple (PVar "x") (PVar "y")) (EIf (EBinOp "<=" (EVar "sa") (EVar "sb")) (ETuple (EVar "sa") (EVar "sb")) (ETuple (EVar "sb") (EVar "sa")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "authority index mismatch: ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString "; an authority in a type argument is invariant, so write the same index on both sides, or one variable in place of both"))))))
(DTypeSig true "authorityOrderMsg" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "authorityOrderMsg" ((PVar "a") (PVar "b") (PTuple (PVar "oa") (PVar "ob"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "said") (EMatch (ETuple (EApp (EApp (EApp (EVar "writtenAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "a")) (EApp (EApp (EApp (EVar "writtenAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "sa")) (PCon "Some" PWild)) ((GBool (EApp (EApp (EVar "sameBinderName") (EVar "a")) (EVar "b")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " is used at a label that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString " and at one that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString "")))) (arm (PTuple (PCon "Some" (PVar "sa")) (PCon "Some" (PVar "sb"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString "")))) (arm (PTuple (PCon "Some" (PVar "sa")) (PCon "None")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString " and what it meets here compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString "")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "sb"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString " and what it meets here compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString "")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "an authority that compares ")) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString " meets one that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString " here")))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "authority index mismatch: ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "; one pattern admits different strings in each, so the two are different authorities however they are spelt"))))))
(DTypeSig false "writtenAuthority" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writtenAuthority" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "isNone") (EApp (EVar "authvarName") (EVar "cell"))))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "q"))))))
(DTypeSig false "sameBinderName" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "sameBinderName" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authNorm") (EVar "a")) (EApp (EVar "authNorm") (EVar "b"))) (arm (PTuple (PCon "AVar" (PVar "x")) (PCon "AVar" (PVar "y"))) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "authvarName") (EVar "x"))) (EBinOp "==" (EApp (EVar "authvarName") (EVar "x")) (EApp (EVar "authvarName") (EVar "y"))))) (arm PWild () (EVar "False"))))
(DTypeSig true "authorityCoverMsg" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "authorityCoverMsg" ((PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "lower"))) (DoLet false false (PVar "hi") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "upper"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "authority index mismatch: ")) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " is not covered by "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; stay within "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ", or widen the row's authority for the label"))))))
(DTypeSig true "authorityTermTextIn" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "authorityTermTextIn" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EIf (EApp (EVar "authIsTop") (EVar "q")) (ELit (LString "the whole domain")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))))
(DTypeSig true "residualFailureMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "residualFailureMsg" ((PVar "callee") (PVar "lo") (PVar "hi") (PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "callee"))) (ELit (LString "` needs "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " to lie within "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " here, but this use does not satisfy it; pass values whose authorities do"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))
(DTypeSig true "residualOrderMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "String")))))))
(DFunDef false "residualOrderMsg" ((PVar "callee") (PVar "hi") (PVar "label") (PVar "upper") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "callee"))) (ELit (LString "` needs "))) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))) (ELit (LString ", which compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "p"))))) (ELit (LString ", to lie within "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ", which compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "upper"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "orderRemedy") (EVar "label")) (EVar "upper")))) (ELit (LString ""))))
(DTypeSig true "starSpelling" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "starSpelling" ((PVar "n") (PCon "Some" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` pattern-ranging, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String @"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*)` or `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*)`"))))
(DFunDef false "starSpelling" ((PVar "n") (PCon "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` pattern-ranging, `@L*` or `Authority L*`"))))
(DTypeSig true "paramVarianceMismatchMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "paramVarianceMismatchMsg" ((PVar "here") (PVar "l1") (PVar "l2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect row mismatch inside a non-covariant type argument: <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l1")))) (ELit (LString "> vs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l2")))) (ELit (LString ">; the two rows must be equal here, so write the same row on both sides, or eta-expand a freshly built function, `(s => f s)`"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "one"))) (EVar "l1")) (ELit (LString "other"))) (EVar "l2")))) (ELit (LString ""))))
(DTypeSig true "instanceRowsDifferMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "instanceRowsDifferMsg" ((PVar "iface") (PVar "heads") (PVar "goals")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "heads")))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "goals")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` is the instance for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`, and an instance holds only at the effect rows its head writes; the two differ in a row, so give this use the head's own type (an annotation fixes a row that is inferred) or declare the instance at this row"))))))
(DTypeSig true "instanceHeadDiffersMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "instanceHeadDiffersMsg" ((PVar "iface") (PVar "heads") (PVar "goals")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "heads")))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "goals")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` is the instance for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`, and it matches this use only with an effect row or an authority left out: where the head writes one type, the use has types that differ in one. An instance converts neither, so give those positions one type"))))))
(DTypeSig true "instanceQualifiersDifferMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "instanceQualifiersDifferMsg" ((PVar "iface") (PVar "heads") (PVar "goals")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "heads")))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "goals")))) (DoLet false false (PVar "remedy") (EMatch (EVar "heads") (arm (PList (PVar "one")) () (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EListLit (EVar "one"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "annotate the value at `")) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString "` to forget its authority, as in `(e : "))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString ")`, or the container holding it at its type, as in `(xs : List "))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ")`")))))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "use it at `")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "`, where an annotation forgets its authority")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` is the instance for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`, and an instance of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` holds only at the type its head writes, which carries no authority: through `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` it can hand on a value bounded by nothing, so "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ", or declare the instance over a type variable where the qualifier sits so the qualifier travels with it"))))))
(DTypeSig true "constraintElsewhereHelp" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "constraintElsewhereHelp" ((PVar "iface") (PVar "stated") (PVar "goals")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "held") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "stated")))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "goals")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the constraints in scope give `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString "`, which does not answer `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`: the two differ in an effect row or an authority, and a constraint answers a goal only at its own; state the constraint at the goal's type"))))))
(DTypeSig true "elselessIfHelp" (TyCon "String"))
(DFunDef false "elselessIfHelp" () (ELit (LString "an `if` without `else` has type Unit, so add an `else` branch or make the `then` branch Unit")))
(DTypeSig true "appendsNumber" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "appendsNumber" ((PVar "a") (PVar "b")) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "a")) (EApp (EVar "isNumber") (EVar "b"))) (EBinOp "&&" (EApp (EVar "isNumber") (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "b")))))
(DTypeSig false "isNumber" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isNumber" ((PVar "t")) (EBinOp "||" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Int"))) (EVar "t")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Float"))) (EVar "t"))))
(DTypeSig true "interpolateHelp" (TyCon "String"))
(DFunDef false "interpolateHelp" () (ELit (LString "`++` joins two strings; to put a number in one, interpolate it, as in `\"total: \\{n}\"`")))
(DTypeSig true "constrainedApplicationText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "constrainedApplicationText" ((PVar "app") (PVar "plain") (PVar "ifaces")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "`"))))) (EVar "ifaces")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "app"))) (ELit (LString "` is a value whose type implements "))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ", and `"))) (EApp (EVar "$core.display") (EVar "plain"))) (ELit (LString "` is not"))))))
(DTypeSig true "unitTwinText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unitTwinText" ((PVar "callee")) (EIf (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "forEach"))) (EVar "callee")) (EApp (EVar "Some") (ELit (LString "`forEach` takes a function that returns a `Thenable`, such as an `Option` or an `Async`; for one that returns `Unit`, write `each`"))) (EVar "None")))
(DTypeSig true "sameSpellingHint" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "sameSpellingHint" ((PVar "here") (PVar "a") (PVar "b")) (EApp (EApp (EVar "map") (EApp (EVar "idConflictHelp") (EVar "here"))) (EApp (EApp (EVar "sameSpelledTypes") (EVar "a")) (EVar "b"))))
(DTypeSig false "sameSpelledTypes" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "HeadClash")))))
(DFunDef false "sameSpelledTypes" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b"))) (EApp (EApp (EVar "headIdConflict") (EVar "a")) (EVar "b")) (EIf (EVar "otherwise") (EApp (EApp (EVar "firstIdConflict") (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "typeMismatchMsg" (TyFun (TyCon "TypeScope") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "typeMismatchMsg" ((PVar "scope") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "mismatchSides") (EVar "scope")) (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: ")) (EApp (EVar "$core.display") (EVar "left"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "right"))) (ELit (LString ""))))))
(DTypeSig true "exportedIntHelp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "exportedIntHelp" ((PVar "n") (PVar "mid")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "optionOr") (EVar "mid")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "mid"))))) (DoLet false false (PVar "bare") (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "n"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an `Int` in `"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "`, as a whole number declared with no type is; write `"))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString " : Float` there, or `intToFloat "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` here"))))))
(DTypeSig true "swappedArgumentsHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "swappedArgumentsHelp" ((PVar "callee") (PVar "functionFirst")) (EBlock (DoLet false false (PVar "order") (EIf (EVar "functionFirst") (ELit (LString "the function before the value")) (ELit (LString "the value before the function")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString "this call"))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "callee")))) (ELit (LString " takes "))) (EApp (EVar "$core.display") (EVar "order"))) (ELit (LString ": these two arguments are in each other's place"))))))
(DTypeSig true "performingLocalHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "performingLocalHelp" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` keeps one type for all its uses, because its right-hand side performs effects and is evaluated once; a function, `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " () = ...`, is evaluated at each call `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " ()` and may have another type at each"))))
(DTypeSig true "mismatchSides" (TyFun (TyCon "TypeScope") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mismatchSides" ((PVar "scope") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "plain") (EApp (EApp (EApp (EVar "renderedSides") (EVar "scope")) (EApp (EVar "unqualified") (EVar "a"))) (EApp (EVar "unqualified") (EVar "b")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "plain")) (EApp (EVar "snd") (EVar "plain"))) (EApp (EApp (EApp (EVar "renderedSides") (EVar "scope")) (EVar "a")) (EVar "b")) (EVar "plain")))))
(DTypeSig false "renderedSides" (TyFun (TyCon "TypeScope") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "renderedSides" ((PVar "scope") (PVar "a") (PVar "b")) (EMatch (EApp (EApp (EVar "qualifyTypes") (EVar "scope")) (EListLit (EVar "a") (EVar "b"))) (arm (PList (PVar "left") (PVar "right")) () (ETuple (EApp (EApp (EVar "ppMonoIn") (EApp (EVar "labelIn") (EVar "scope"))) (EVar "left")) (EApp (EApp (EVar "ppMonoIn") (EApp (EVar "labelIn") (EVar "scope"))) (EVar "right")))) (arm PWild () (ETuple (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b"))))))
(DTypeSig true "unqualified" (TyFun (TyCon "Mono") (TyCon "Mono")))
(DFunDef false "unqualified" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "TApp") (EApp (EVar "unqualified") (EVar "f"))) (EApp (EVar "unqualified") (EVar "x")))) (arm (PCon "TFun" (PVar "d") (PVar "row") (PVar "r")) () (EApp (EApp (EApp (EVar "TFun") (EApp (EVar "unqualified") (EVar "d"))) (EVar "row")) (EApp (EVar "unqualified") (EVar "r")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "unqualified") (EVar "inner"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "t"))))
(DTypeSig false "optionOfOtherHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "optionOfOtherHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EApp (EApp (EVar "isOptionOf") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "isOptionOf") (EVar "b")) (EVar "a"))) (EApp (EVar "Some") (ELit (LString "one side is an `Option` of the other, a value that may be absent; match on `Some` and `None`, or give a default with `optionOr`"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isOptionOf" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isOptionOf" ((PVar "opt") (PVar "plain")) (EMatch (EApp (EVar "normalize") (EVar "opt")) (arm (PCon "TApp" (PVar "h") (PVar "x")) () (EBinOp "&&" (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Option"))) (EVar "h")) (EBinOp "==" (EApp (EVar "ppMono") (EVar "x")) (EApp (EVar "ppMono") (EVar "plain"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "arrayListHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "arrayListHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Array"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Array"))) (EVar "b")))) (EApp (EVar "Some") (ELit (LString "one side is an `Array` and the other a `List`: `[|1, 2|]` is an array and `[1, 2]` a list; `array.fromList` makes an array of a list, and `toList` a list of an array"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "builtinHeadIs" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "builtinHeadIs" ((PVar "name") (PVar "t")) (EBinOp "==" (EApp (EVar "headTyconMono") (EVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EVar "OriginBuiltin")) (EVar "name")))))
(DTypeSig true "shapeMismatchHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "shapeMismatchHint" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "findMap") (ELam ((PVar "hint")) (EApp (EApp (EVar "hint") (EVar "a")) (EVar "b")))) (EListLit (EVar "optionOfOtherHint") (EVar "optionResultHint") (EVar "stringContainerHint") (EVar "arrayListHint") (EVar "intFloatHint") (EVar "charHint") (EVar "refHint"))))
(DTypeSig false "stringCharsHelp" (TyCon "String"))
(DFunDef false "stringCharsHelp" () (ELit (LString "a `String` is not a container: `string.chars` gives the list of its characters, and `string.fromChars` makes a string of such a list")))
(DTypeSig false "stringContainerHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stringContainerHint" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "holdsChars" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" PWild (PVar "x")) () (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Char"))) (EVar "x")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isNone") (EApp (EVar "headTyconMono") (EVar "t"))) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "t"))) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Array"))) (EVar "t"))))) (arm PWild () (EVar "False")))))) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "a")) (EApp (EVar "holdsChars") (EVar "b"))) (EBinOp "&&" (EApp (EVar "holdsChars") (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "b")))) (EApp (EVar "Some") (EVar "stringCharsHelp")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "optionResultHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "optionResultHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Option"))) (EVar "a")) (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Result"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Result"))) (EVar "a")) (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Option"))) (EVar "b")))) (EApp (EVar "Some") (ELit (LString "one side is an `Option`, `Some x` or `None`, and the other a `Result`, `Ok x` or `Err e`; `okOr e` makes a `Result` of an `Option`, and `toOption` an `Option` of a `Result`"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludeHeadIs" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "preludeHeadIs" ((PVar "name") (PVar "t")) (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "isPreludeOrUnstamped") (EVar "o")))) (arm PWild () (EVar "False"))))
(DTypeSig false "intFloatHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "intFloatHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Int"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Float"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Float"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Int"))) (EVar "b")))) (EApp (EVar "Some") (ELit (LString "an `Int` is not converted to a `Float` by itself; write `intToFloat n`, or `floatToInt x` to drop a fraction"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "charHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "charHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Char"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Char"))) (EVar "b")))) (EApp (EVar "Some") (ELit (LString "`'a'` is a `Char` and `\"a\"` a `String`; `charToStr c` makes a string of a character"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "refHint" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "isRef" (clause ((PVar "t")) (EBinOp "==" (EApp (EVar "headTyconMono") (EVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EVar "OriginBuiltin")) (ELit (LString "Ref")))))))) (EIf (EBinOp "&&" (EBinOp "/=" (EApp (EVar "isRef") (EVar "a")) (EApp (EVar "isRef") (EVar "b"))) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isUnboundTvar") (EVar "a")) (EApp (EVar "isUnboundTvar") (EVar "b"))))) (EApp (EVar "Some") (ELit (LString "a `Ref` is a cell: `Ref 0` makes one and `!r` reads it, so only a name bound to a `Ref` can be written"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "functionValueHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "functionValueHint" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "valueSide" (clause ((PVar "d") (PVar "other")) (EIf (EApp (EVar "isUnboundTvar") (EVar "other")) (EVar "None") (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Unit"))) (EVar "d")) (EApp (EVar "Some") (ELit (LString "one side is a function that was not called; give it its argument, `()`"))) (EIf (EVar "otherwise") (EApp (EVar "Some") (ELit (LString "one side is a function: a call is missing an argument or has two in the other order, or a definition and its signature take different numbers of parameters"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a")) (EApp (EVar "normalize") (EVar "b"))) (arm (PTuple (PCon "TFun" PWild PWild PWild) (PCon "TFun" PWild PWild PWild)) () (EVar "None")) (arm (PTuple (PCon "TFun" (PVar "d") PWild PWild) (PVar "other")) () (EApp (EApp (EVar "valueSide") (EVar "d")) (EVar "other"))) (arm (PTuple (PVar "other") (PCon "TFun" (PVar "d") PWild PWild)) () (EApp (EApp (EVar "valueSide") (EVar "d")) (EVar "other"))) (arm PWild () (EVar "None")))))
(DTypeSig true "shapeOfGoalHint" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "shapeOfGoalHint" ((PLit (LString "Num")) (PVar "arg")) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "arg")) (EApp (EVar "Some") (ELit (LString "`+` adds numbers; join strings with `++`, and put a number in one as `\"total: \\{n}\"`"))) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "arg")) (EApp (EVar "Some") (ELit (LString "`+` adds numbers; join lists with `++`"))) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Unit"))) (EVar "arg")) (EApp (EVar "Some") (EVar "argumentInParens")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "shapeOfGoalHint" ((PLit (LString "Semigroup")) (PVar "arg")) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Unit"))) (EVar "arg")) (EApp (EVar "Some") (EVar "argumentInParens")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "shapeOfGoalHint" (PWild (PVar "arg")) (EMatch (EApp (EVar "normalize") (EVar "arg")) (arm (PCon "TFun" PWild PWild PWild) () (EApp (EVar "Some") (ELit (LString "this value is a function, so a call is probably missing an argument")))) (arm PWild () (EVar "None"))))
(DTypeSig true "listElementHint" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "listElementHint" ((PVar "target")) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "target")) (EApp (EVar "Some") (ELit (LString "a `List` has no element to set; `updateAt i x xs` of `list` makes the changed list, and `array.fromList` an `Array`"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "argumentInParens" (TyCon "String"))
(DFunDef false "argumentInParens" () (ELit (LString "a call takes its argument before an operator does; write `println (a ++ b)`")))
(DTypeSig true "noMethodsHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "noMethodsHelp" ((PVar "fname")) (EBinOp "++" (EBinOp "++" (ELit (LString "a value has no methods; a function comes before its arguments, as in `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString " x`"))))
(DTypeSig false "lowerTypeNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lowerTypeNote" ((PVar "names")) (EMatch (EApp (EApp (EVar "findMap") (EVar "lowerTypeHelp")) (EVar "names")) (arm (PCon "Some" (PVar "help")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "help"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "isPreludeOrUnstamped" (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))
(DFunDef false "isPreludeOrUnstamped" ((PCon "OriginModule" (PVar "m"))) (EBinOp "==" (EVar "m") (ELit (LString "core"))))
(DFunDef false "isPreludeOrUnstamped" (PWild) (EVar "True"))
(DTypeSig false "idConflictHelp" (TyFun (TyCon "String") (TyFun (TyCon "HeadClash") (TyCon "String"))))
(DFunDef false "idConflictHelp" ((PVar "here") (PRec "HeadClash" ((rf "name" None) (rf "left" None) (rf "right" None)) false)) (EBlock (DoLet false true (PVar "phrase") (ELam ((PVar "origin")) (EMatch (EVar "origin") (arm (PCon "OriginModule" (PVar "m")) ((GBool (EBinOp "==" (EVar "m") (EVar "here")))) (ELit (LString "this module"))) (arm PWild () (EApp (EVar "originPhrase") (EVar "origin")))))) (DoLet false false (PVar "remedy") (EIf (EBinOp "||" (EApp (EVar "isPreludeOrigin") (EVar "left")) (EApp (EVar "isPreludeOrigin") (EVar "right"))) (ELit (LString "build this value with a constructor or function of the type this position expects")) (ELit (LString "import the one you mean instead of declaring a second type with that name")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "two different types share the name `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: one comes from "))) (EApp (EVar "$core.display") (EApp (EVar "phrase") (EVar "left")))) (ELit (LString ", the other from "))) (EApp (EVar "$core.display") (EApp (EVar "phrase") (EVar "right")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))
(DTypeSig true "sharedLabelClause" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))))
(DFunDef false "sharedLabelClause" ((PVar "here") (PVar "one") (PVar "xs") (PVar "other") (PVar "ys")) (EMatch (EApp (EApp (EVar "sharedLabel") (EVar "xs")) (EVar "ys")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "y"))) () (EBlock (DoLet false false (PVar "lead") (EIf (EBinOp "==" (EVar "one") (ELit (LString "one"))) (EVar "one") (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; two different effects share the name `")) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "x")))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString " comes from "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "labelOriginPhrase") (EVar "here")) (EVar "x")))) (ELit (LString ", the "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "labelOriginPhrase") (EVar "here")) (EVar "y")))) (ELit (LString ""))))))))
(DTypeSig false "sharedLabel" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyTuple (TyCon "Atom") (TyCon "Atom"))))))
(DFunDef false "sharedLabel" ((PVar "xs") (PVar "ys")) (EApp (EApp (EVar "findMap") (ELam ((PVar "x")) (EApp (EApp (EVar "map") (ELam ((PVar "y")) (ETuple (EVar "x") (EVar "y")))) (EApp (EApp (EVar "find") (EApp (EVar "sharesLabelSpelling") (EVar "x"))) (EVar "ys"))))) (EVar "xs")))
(DTypeSig true "pathRefusalClause" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))
(DFunDef false "pathRefusalClause" ((PVar "xs") (PVar "ys")) (EBlock (DoLet false false (PVar "refusalIn") (ELam ((PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "y")) (EBinOp "==" (EApp (EVar "atomKey") (EVar "x")) (EApp (EVar "atomKey") (EVar "y"))))) (EVar "ys"))) (ELam ((PVar "y")) (EApp (EApp (EVar "authorityPathRefusal") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y"))))))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (EVar "refusalIn")) (EVar "xs")) (arm (PCon "Some" (PVar "why")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EVar "pathRefusalText") (EVar "why")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig true "authorityPathRefusal" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "PathRefusal")))))
(DFunDef false "authorityPathRefusal" ((PVar "lower") (PVar "upper")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "authConsts") (EVar "lower"))) (ELam ((PVar "los")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "authConsts") (EVar "upper"))) (ELam ((PVar "his")) (ELet false (PVar "outside") (EApp (EApp (EVar "filterList") (ELam ((PVar "lo")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "dsub") (EVar "lo"))) (EVar "his"))))) (EVar "los")) (EApp (EApp (EVar "findMap") (ELam ((PVar "lo")) (EApp (EApp (EVar "findMap") (EApp (EVar "pathRefusal") (EVar "lo"))) (EVar "his")))) (EVar "outside"))))))))
(DTypeSig true "orderRefusal" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Param")))))
(DFunDef false "orderRefusal" ((PVar "lower") (PVar "upper")) (EMatch (ETuple (EApp (EVar "authConsts") (EVar "lower")) (EApp (EVar "authConsts") (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "los")) (PCon "Some" (PAs "his" (PCons PWild PWild)))) () (EBlock (DoLet false false (PVar "foreign") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EApp (EVar "orderKey") (EVar "p")) (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isSubTop") (EVar "p")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "h")) (EBinOp "==" (EApp (EVar "orderKey") (EVar "h")) (EApp (EVar "orderKey") (EVar "p"))))) (EVar "his")))))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "p")) (EIf (EApp (EVar "foreign") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EVar "None")))) (EVar "los"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "namePatternRefusal" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Param")))))
(DFunDef false "namePatternRefusal" ((PVar "lower") (PVar "upper")) (EMatch (ETuple (EApp (EVar "authConsts") (EVar "lower")) (EApp (EVar "authConsts") (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "los")) (PCon "Some" (PCons (PAs "bound" (PCon "PProgram" (PCon "Some" PWild))) PWild))) () (EApp (EApp (EVar "findMap") (ELam ((PVar "p")) (EMatch (EVar "p") (arm (PCon "PPrefix" (PCon "Some" PWild)) ((GBool (EApp (EVar "isSubTop") (EApp (EApp (EVar "retagParam") (EVar "bound")) (EVar "p"))))) (EApp (EVar "Some") (EVar "p"))) (arm PWild () (EVar "None"))))) (EVar "los"))) (arm PWild () (EVar "None"))))
(DTypeSig true "refusalSubject" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "refusalSubject" ((PLit (LString ""))) (ELit (LString "the value here")))
(DFunDef false "refusalSubject" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig true "namePatternRefusalMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyCon "String")))))
(DFunDef false "namePatternRefusalMsg" ((PVar "name") (PVar "hi") (PVar "p")) (EBlock (DoLet false false (PVar "lo") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches the text "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ", which holds paths as well as program names, where its declared bound "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " holds program names alone; bound the value by `@Exec "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString "`, or widen the declared bound to the label bare"))))))
(DTypeSig true "orderRefusalMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "String")))))))
(DFunDef false "orderRefusalMsg" ((PVar "name") (PVar "hi") (PVar "label") (PVar "upper") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))) (ELit (LString ", which compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "p"))))) (ELit (LString ", where its declared bound "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "upper"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "orderRemedy") (EVar "label")) (EVar "upper")))) (ELit (LString ""))))
(DTypeSig false "orderRemedy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Param") (TyCon "String"))))
(DFunDef false "orderRemedy" ((PVar "label") (PVar "upper")) (EBlock (DoLet false false (PVar "remedy") (EMatch (EVar "label") (arm (PCon "Some" (PVar "l")) ((GBool (EBinOp "==" (EApp (EVar "orderKey") (EVar "upper")) (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "so name the label in the bound, as in `@")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "upper"))))) (ELit (LString "`")))) (arm PWild () (ELit (LString "so a value of one is not within the other"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "one pattern admits different strings in each, ")) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))
(DTypeSig true "qualifierLabelOrderMsg" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "String")))))
(DFunDef false "qualifierLabelOrderMsg" ((PVar "l") (PVar "own") (PVar "top")) (EIf (EBinOp "==" (EApp (EVar "orderKey") (EVar "own")) (EApp (EVar "orderKey") (EVar "top"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` and the qualifier's other terms are of different domains; a qualifier's terms are of one label's domain"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "own"))))) (ELit (LString " and the qualifier's other terms compare "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "top"))))) (ELit (LString "; a qualifier's terms are of one label's domain"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "pathRefusalText" (TyFun (TyCon "PathRefusal") (TyCon "String")))
(DFunDef false "pathRefusalText" ((PCon "ClimbsOut")) (ELit (LString "a `..` after a named directory is not resolved, because the directory can be a symlink")))
(DFunDef false "pathRefusalText" ((PCon "FinalDots" (PVar "dots"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the path's last component `")) (EApp (EVar "$core.display") (EVar "dots"))) (ELit (LString "` names a directory, not a file whose name begins with `"))) (EApp (EVar "$core.display") (EVar "dots"))) (ELit (LString "`"))))
(DFunDef false "pathRefusalText" ((PCon "NoSeparator")) (ELit (LString "a path with no `/` after the directory's name may be a sibling of the directory, and a `/` is read only where the append writes it")))
(DTypeSig false "textRefusalText" (TyFun (TyCon "PathRefusal") (TyCon "String")))
(DFunDef false "textRefusalText" ((PCon "ClimbsOut")) (ELit (LString "a `..` there may lead anywhere")))
(DFunDef false "textRefusalText" ((PCon "FinalDots" (PVar "dots"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a last component `")) (EApp (EVar "$core.display") (EVar "dots"))) (ELit (LString "` there is no name that begins with `"))) (EApp (EVar "$core.display") (EVar "dots"))) (ELit (LString "`"))))
(DFunDef false "textRefusalText" ((PCon "NoSeparator")) (EApp (EVar "pathRefusalText") (EVar "NoSeparator")))
(DTypeSig true "textBoundRefusalText" (TyFun (TyCon "PathRefusal") (TyCon "String")))
(DFunDef false "textBoundRefusalText" ((PVar "why")) (EBinOp "++" (EBinOp "++" (ELit (LString "the bound compares text, but a value it holds may be used where a path is taken, and ")) (EApp (EVar "$core.display") (EApp (EVar "textRefusalText") (EVar "why")))) (ELit (LString ""))))
(DTypeSig true "plainPartMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "plainPartMsg" ((PVar "name") (PVar "hi")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " has a part read as a plain `String` where the type here bounds it by "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; what is stored in place has one type, so write the bounded type on the value given for the part, as in `(value : T)` for a part of type `T`"))))
(DTypeSig true "starBoundMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "starBoundMsg" ((PVar "name") (PVar "hi") (PVar "isIndex")) (EBlock (DoLet false false (PTuple (PVar "place") (PVar "remedy")) (EIf (EVar "isIndex") (ETuple (ELit (LString "the value's type has the index")) (ELit (LString "write the index for the whole domain, `*` with no quotes"))) (ETuple (ELit (LString "its declared bound is")) (ELit (LString "leave the bound out, since a plain `String` is a value of any authority"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches the whole domain where "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ", which holds every text but the empty one; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))
(DTypeSig false "sharesLabelSpelling" (TyFun (TyCon "Atom") (TyFun (TyCon "Atom") (TyCon "Bool"))))
(DFunDef false "sharesLabelSpelling" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "atomLabel") (EVar "a")) (EApp (EVar "atomLabel") (EVar "b"))) (EBinOp "/=" (EApp (EVar "atomKey") (EVar "a")) (EApp (EVar "atomKey") (EVar "b")))))
(DTypeSig false "labelOriginPhrase" (TyFun (TyCon "String") (TyFun (TyCon "Atom") (TyCon "String"))))
(DFunDef false "labelOriginPhrase" ((PVar "here")) (EBinOp ">>" (EBinOp ">>" (EVar "atomLabelOf") (EVar "effLabelOrigin")) (EApp (EVar "originPhraseIn") (EVar "here"))))
(DTypeSig true "doRequiresMonadMsg" (TyCon "String"))
(DFunDef false "doRequiresMonadMsg" () (ELit (LString "`do` needs a value whose type implements `Thenable`, such as `Option` or `Result`; for IO sequencing use a bare indented block instead of `do`")))
(DTypeSig true "deferRequiresMonadMsg" (TyCon "String"))
(DFunDef false "deferRequiresMonadMsg" () (ELit (LString "`defer` needs a value whose type implements `DeferredThenable`, such as `Async`; for `Option`, `Result` or `List` use `do` instead")))
(DTypeSig true "bindOutsideDoMsg" (TyCon "String"))
(DFunDef false "bindOutsideDoMsg" () (ELit (LString "`<-` is only valid inside a `do` block; outside one, bind the value with `let x = ...`")))
(DTypeSig true "qualifierBinderTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifierBinderTypeMsg" ((PVar "n") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "named argument `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has type `"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "`, but a qualifier names it as an authority, and only a `String` argument has one; qualify by a `String` argument or drop `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` from the qualifier"))))
(DTypeSig true "binderNoDomainMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binderNoDomainMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the qualifier names `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, but no binder domain, effect atom or index in this signature gives it a domain; write one on the binder, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String @FileRead)`, or name the label it bounds, `<FileRead "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ">`"))))
(DTypeSig true "fieldBinderMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fieldBinderMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used as an authority, but an argument of a field's type binds none; give the type an `Authority` parameter, such as `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Authority FileRead)`, and write the argument as `String @"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig true "nestedBinderMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nestedBinderMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used as an authority, but only a signature's own arguments bind one, not those of a function type inside it; bind `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` on the signature, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String) ->`, and write the inner argument as `String @"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig true "joinDomainMsg" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDomainMsg" ((PVar "ns")) (EBinOp "++" (EBinOp "++" (ELit (LString "the joined qualifier ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EApp (EApp (EVar "map") (EVar "EPName")) (EVar "ns"))))) (ELit (LString " joins authorities from different domains; qualify by authorities of one label's domain"))))
(DTypeSig true "nameNotAuthorityMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nameNotAuthorityMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used as an authority, but nothing binds it as one; bind it as a named argument, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String) ->`, or an `Authority`-kinded index"))))
(DTypeSig true "rowKindMismatchMsg" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "rowKindMismatchMsg" ((PVar "labels") (PVar "tail")) (EBinOp "++" (EBinOp "++" (ELit (LString "the row <")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "labels")) (EVar "tail")))) (ELit (LString "> is written at a type-argument position that is not row-kinded; write an ordinary type here"))))
(DData Public "ShownRow" () ((variant "ShownRow" (ConPos (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig false "broughtBy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "broughtBy" () (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "alias")) (EBinOp "++" (EBinOp "++" (ELit (LString ", which the alias `")) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "` brings,"))))))
(DTypeSig true "rowUnderRowMsg" (TyFun (TyCon "ShownRow") (TyFun (TyCon "ShownRow") (TyCon "String"))))
(DFunDef false "rowUnderRowMsg" ((PCon "ShownRow" (PVar "outer") (PVar "outerTail") (PVar "outerAlias")) (PCon "ShownRow" (PVar "under") (PVar "underTail") (PVar "underAlias"))) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "map") (EVar "ppEffAtomTy")) (EVar "outer"))) (DoLet false false (PVar "more") (EApp (EApp (EVar "filter") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "ppEffAtomTy") (EVar "atom"))) (EVar "written"))))) (EVar "under"))) (DoLet false false (PVar "tails") (EBinOp "++" (EVar "outerTail") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EVar "outerTail"))))) (EVar "underTail")))) (DoLet false false (PVar "above") (EIf (EBinOp "==" (EVar "outerAlias") (EVar "underAlias")) (EVar "None") (EVar "outerAlias"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the row <")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "under")) (EVar "underTail")))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EVar "broughtBy") (EVar "underAlias")))) (ELit (LString " is written under the row <"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "outer")) (EVar "outerTail")))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EVar "broughtBy") (EVar "above")))) (ELit (LString ", and a result carries one row; write the atoms in one row, <"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EBinOp "++" (EVar "outer") (EVar "more"))) (EVar "tails")))) (ELit (LString ">"))))))
(DTypeSig true "headRowMsg" (TyFun (TyCon "String") (TyFun (TyCon "ShownRow") (TyCon "String"))))
(DFunDef false "headRowMsg" ((PVar "place") (PCon "ShownRow" (PVar "labels") (PVar "tail") (PVar "alias"))) (EBlock (DoLet false false (PVar "row") (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "labels")) (EVar "tail")))) (ELit (LString ">")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the row ")) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "broughtBy") (EVar "alias")))) (ELit (LString " leads "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ", where no arrow carries it: an instance is chosen by the type under the row, and a method performs what its interface's signature says; write the type without the row"))))))
(DTypeSig true "strayRowMsg" (TyFun (TyCon "ShownRow") (TyCon "String")))
(DFunDef false "strayRowMsg" ((PCon "ShownRow" (PVar "labels") (PVar "tail") (PVar "alias"))) (EBlock (DoLet false false (PVar "row") (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "labels")) (EVar "tail")))) (ELit (LString ">")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the row ")) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "broughtBy") (EVar "alias")))) (ELit (LString " is on no arrow here, so nothing would carry it; write it before the result of the arrow that performs it, as in `A -> "))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString " B`"))))))
(DTypeSig true "aliasArityMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "aliasArityMsg" ((PVar "n") (PVar "expected") (PVar "got")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type alias `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` takes "))) (EApp (EVar "$core.display") (EApp (EVar "argumentCount") (EVar "expected")))) (ELit (LString " but is applied to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "got")))) (ELit (LString ""))))
(DTypeSig false "argumentCount" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "argumentCount" ((PLit (LInt 1))) (ELit (LString "1 argument")))
(DFunDef false "argumentCount" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " arguments"))))
(DTypeSig true "ordinaryInPatternSlotMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ordinaryInPatternSlotMsg" ((PVar "n") (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` ranges over every authority of `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`, but it fills an `Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*` slot, which takes only patterns; declare `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` pattern-ranging, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String @"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*)` or `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*)`"))))
(DTypeSig true "exactInPatternSlotMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "exactInPatternSlotMsg" ((PVar "l") (PVar "written") (PVar "closed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is an exact element of `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`, but it fills an `Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*` slot, which takes only patterns; write the least pattern that holds it, `"))) (EApp (EVar "$core.display") (EVar "closed"))) (ELit (LString "`, or `*`"))))
(DTypeSig true "authorityAsTypeMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "authorityAsTypeMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an authority binder but is used here as a type; write a different name for the type variable"))))
(DTypeSig true "authorityTermAsTypeMsg" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "String")))
(DFunDef false "authorityTermAsTypeMsg" ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the authority term `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "p")))) (ELit (LString "` is written where a type goes; it belongs in an `Authority`-kinded type argument such as `Handle "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "p")))) (ELit (LString "`"))))
(DTypeSig true "typeVarAsAuthorityMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typeVarAsAuthorityMsg" ((PVar "n") (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type variable, but this slot is `Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`; declare a parameter of the type as one in its head, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ")`, or write an authority here: a binder's name, or a term such as `\"pattern/*\"` or `*`"))))
(DTypeSig true "typeAsAuthorityMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typeAsAuthorityMsg" ((PVar "ty") (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "` is a type, but this slot is `Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`; write an authority here: a binder's name, a literal of the label's domain, or `*`"))))
(DTypeSig true "typeInRowSlotMsg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "typeInRowSlotMsg" ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "the type `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "` is written at a row-kinded type-argument position; write an effect row here, such as `<>`, `<Stdout>` or `<IO | e>`"))))
(DTypeSig true "existentialScopeMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "existentialScopeMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "this pattern opens the existential authority `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EVar "name")))) (ELit (LString "`, which only a `match` arm or a function clause can scope; match on the value, or take it as a clause parameter"))))
(DTypeSig true "orTooManyMsg" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "orTooManyMsg" ((PVar "n") (PVar "cap")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the or-patterns here expand to ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " alternatives, over the limit of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cap")))) (ELit (LString "; split the pattern into nested matches"))))
(DTypeSig true "discardedValueMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "discardedValueMsg" ((PVar "desc")) (EBinOp "++" (EBinOp "++" (ELit (LString "this statement's value (")) (EApp (EVar "$core.display") (EVar "desc"))) (ELit (LString ") is discarded; only a `Unit` expression may stand alone as a statement"))))
(DTypeSig true "discardedValueFix" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))
(DFunDef false "discardedValueFix" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild))) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "sl")) (EVar "sc")) (ELit (LString "let _ = ")))))
(DFunDef false "discardedValueFix" ((PCon "None")) (EVar "None"))
(DTypeSig true "fieldNotInAllCtorsMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "fieldNotInAllCtorsMsg" ((PVar "fname") (PVar "tname") (PVar "sib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` is not declared by every constructor of `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "sib"))) (ELit (LString "` has no `"))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`; match on the constructor instead of using `."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))))
(DTypeSig true "fieldPositionDiffersMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "String"))))))
(DFunDef false "fieldPositionDiffersMsg" ((PVar "fname") (PVar "tname") (PTuple (PVar "a") (PVar "i")) (PTuple (PVar "b") (PVar "j"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` is at different positions in the constructors of `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "`: it is field "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString " of `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` but field "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "j") (ELit (LInt 1)))))) (ELit (LString " of `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`; match on the constructor instead of using `."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))))
(DTypeSig true "fieldTypeDiffersMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "String"))))))))
(DFunDef false "fieldTypeDiffersMsg" ((PVar "fname") (PVar "tname") (PVar "a") (PVar "ta") (PVar "b") (PVar "tb")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "sa") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "ta"))) (DoLet false false (PVar "sb") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "tb"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` has different types in the constructors of `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "`: it is `"))) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` but `"))) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`; match on the constructor instead of using `."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))))))
(DTypeSig true "updateMultiCtorMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "updateMultiCtorMsg" ((PVar "fn") (PVar "tname") (PVar "rname") (PVar "others") (PVar "ctors")) (EBlock (DoLet false false (PVar "pat") (EIf (EApp (EVar "isEmptyL") (EVar "others")) (ELit (LString "...")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "others")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString " = ..."))) (EVar "others")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot update field `")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "` on `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "`, which has more than one constructor ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "ctors"))))) (ELit (LString "); match on the constructor and rebuild the value in its arm, as in `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EVar "pat"))) (ELit (LString " } => "))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EVar "rebuilt"))) (ELit (LString " }`"))))))
(DTypeSig true "variantUpdateBaseMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "variantUpdateBaseMsg" ((PVar "base") (PVar "cname") (PVar "tname") (PVar "ctors")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "ctors")))) (DoExpr (EMatch (EVar "base") (arm (PCon "Some" (PVar "x")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot update `")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "` has more than one constructor ("))) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString "), and `"))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is not bound by a pattern of `"))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot update this value as `")) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "` has more than one constructor ("))) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString "), and only a name bound by a pattern of `"))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "` is known to hold one"))))))))
(DTypeSig true "variantUpdateBaseHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))))
(DFunDef false "variantUpdateBaseHelp" ((PVar "base") (PVar "cname") (PVar "field")) (ELetGroup ((lgb "bindable" (clause ((PCons (PVar "first") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "isLowerAscii") (EVar "first")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (ELit (LChar "."))) (EVar "rest"))))) (clause ((PList)) (EVar "False")))) (EBlock (DoLet false false (PVar "x") (EMatch (EVar "base") (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "bindable") (EApp (EVar "S.chars") (EVar "name"))))) (EVar "name")) (arm PWild () (ELit (LString "v"))))) (DoLet false false (PVar "assigned") (EMatch (EVar "field") (arm (PCon "Some" (PVar "f")) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = ...")))) (arm (PCon "None") () (ELit (LString "..."))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "match on it and update the name the arm binds, as in `")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "@("))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString " { ... }) => "))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "assigned"))) (ELit (LString " }`")))))))
(DTypeSig true "variantUpdateOtherCtorMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "variantUpdateOtherCtorMsg" ((PVar "x") (PVar "cname") (PVar "other") (PVar "declaring")) (EBlock (DoLet false false (PVar "which") (EIf (EBinOp "==" (EVar "other") (EVar "cname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "` that module `"))) (EApp (EVar "$core.display") (EVar "declaring"))) (ELit (LString "` declares"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot update `")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is bound by a pattern of "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ""))))))
(DTypeSig true "ambiguousFieldDeclsMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))) (TyCon "String"))))))
(DFunDef false "ambiguousFieldDeclsMsg" ((PVar "own") (PVar "fname") (PVar "owners") (PVar "cands")) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "cands"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "listLen") (EApp (EVar "dedup") (EVar "keys"))) (EApp (EVar "listLen") (EVar "keys"))) (EApp (EApp (EApp (EVar "ambiguousFieldExampleMsg") (EVar "fname")) (EVar "owners")) (EApp (EApp (EApp (EVar "ownedKeyOr") (EApp (EVar "headL") (EVar "owners"))) (EVar "own")) (EVar "cands"))) (EBlock (DoLet false false (PVar "tys") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "fieldDeclTypeName")) (EVar "cands")))) (DoLet false false (PVar "descrs") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "fieldDeclDescr")) (EVar "cands")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous field `.")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`: it is declared by "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and by "))) (EVar "descrs")))) (ELit (LString " and the record type is undetermined; annotate the record, as in `(r : "))) (EApp (EVar "$core.display") (EApp (EVar "headL") (EVar "tys")))) (ELit (LString ")."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`")))))))))
(DTypeSig false "ownedKeyOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))) (TyCon "String")))))
(DFunDef false "ownedKeyOr" ((PVar "fallback") (PVar "own") (PVar "cands")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "ri"))) (EBinOp "==" (EApp (EVar "recordOwnerModule") (EVar "ri")) (EApp (EVar "Some") (EVar "own"))))) (EVar "cands")) (arm (PCons (PTuple (PVar "k") PWild) PWild) () (EVar "k")) (arm (PList) () (EVar "fallback"))))
(DTypeSig false "fieldDeclTypeName" (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "String")))
(DFunDef false "fieldDeclTypeName" ((PTuple (PVar "k") (PVar "ri"))) (EApp (EApp (EVar "optionOr") (EVar "k")) (EApp (EVar "headTyconNameMono") (EApp (EVar "recordResultMono") (EVar "ri")))))
(DTypeSig false "fieldDeclDescr" (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "String")))
(DFunDef false "fieldDeclDescr" ((PTuple (PVar "k") (PVar "ri"))) (EMatch (EApp (EVar "recordOwnerModule") (EVar "ri")) (arm (PCon "Some" (PVar "mid")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "fieldDeclTypeName") (ETuple (EVar "k") (EVar "ri"))))) (ELit (LString "` from module `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "fieldDeclTypeName") (ETuple (EVar "k") (EVar "ri"))))) (ELit (LString "`"))))))
(DTypeSig false "headL" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "headL" ((PList)) (ELit (LString "")))
(DFunDef false "headL" ((PCons (PVar "x") PWild)) (EVar "x"))
(DTypeSig true "fieldFixFrom" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "fieldFixFrom" ((PCon "Some" (PCon "Loc" (PVar "f") PWild PWild (PVar "el") (PVar "ec"))) (PVar "written") (PVar "sug")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "el")) (EBinOp "+" (EVar "ec") (ELit (LInt 1)))) (EVar "el")) (EBinOp "+" (EBinOp "+" (EVar "ec") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "written")))) (EVar "sug"))))
(DFunDef false "fieldFixFrom" ((PCon "None") PWild PWild) (EVar "None"))
(DTypeSig true "unknownFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unknownFieldMsg" ((PVar "fname") (PVar "rname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "`"))))
(DTypeSig true "undeclaredFieldMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "undeclaredFieldMsg" ((PVar "fname") (PVar "receiver")) (EBlock (DoLet false false (PVar "whose") (EMatch (EVar "receiver") (arm (PCon "Some" (PVar "ty")) () (EBinOp "++" (EBinOp "++" (ELit (LString " in `")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "`")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "whose"))) (ELit (LString ": no record type in scope declares a field of that name"))))))
(DTypeSig true "fieldOfFunctionMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fieldOfFunctionMsg" ((PVar "fname") (PVar "receiver")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "receiver"))) (ELit (LString "`: a function has no fields; to compose functions write `f << g` or `g >> f`, and to use a name a module exports, import it (`import m.{"))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "}`) or qualify it through an alias (`import m as M`, then `M."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`)"))))
(DTypeSig true "abstractFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "abstractFieldMsg" ((PVar "tname") (PVar "fname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "` is exported abstractly, so its field `"))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` is not accessible; declare it `public export` to expose its fields"))))
(DTypeSig true "patternArityMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "patternArityMsg" ((PVar "name") (PVar "takes") (PVar "got")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "constructor `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes "))) (EApp (EVar "$core.display") (EApp (EVar "argumentCount") (EVar "takes")))) (ELit (LString " but this pattern gives it "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "got")))) (ELit (LString ""))))
(DTypeSig true "repeatedFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repeatedFieldMsg" ((PVar "fname") (PVar "rname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "` is given a value twice; keep one of them"))))
(DTypeSig true "repeatedPatFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repeatedPatFieldMsg" ((PVar "fname") (PVar "rname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "` is matched twice; keep one of them"))))
(DTypeSig true "missingFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "missingFieldMsg" ((PVar "fname") (PVar "rname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "missing field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "`"))))
(DTypeSig false "ambiguousFieldExampleMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ambiguousFieldExampleMsg" ((PVar "fname") (PVar "owners") (PVar "example")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous field `.")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`: it is declared by "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "owners"))))) (ELit (LString " and the record type is undetermined; annotate the record, as in `(r : "))) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString ")."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))))
(DTypeSig true "unknownRecordMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unknownRecordMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown record type `")) (EVar "name")) (ELit (LString "`"))))
(DTypeSig true "unknownCtorMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unknownCtorMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EVar "name")) (ELit (LString "`"))))
(DTypeSig true "unboundVarMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unboundVarMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EVar "name")) (ELit (LString "`"))))
(DTypeSig true "u64RangeText" (TyCon "String"))
(DFunDef false "u64RangeText" () (ELit (LString "0..18446744073709551615")))
(DTypeSig true "i64RangeText" (TyCon "String"))
(DFunDef false "i64RangeText" () (ELit (LString "-9223372036854775808..9223372036854775807")))
(DTypeSig true "wideAnnotateHelp" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "wideAnnotateHelp" ((PVar "shown") (PVar "negated")) (EBlock (DoLet false false (PVar "ty") (EIf (EVar "negated") (ELit (LString "I64")) (ELit (LString "U64")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "only a `U64` or an `I64` holds a literal above 2^62; annotate it as `(")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ")`"))))))
(DTypeSig true "bangOnBoolMsg" (TyCon "String"))
(DFunDef false "bangOnBoolMsg" () (ELit (LString "`!` dereferences a `Ref` and does not negate a `Bool`; use `not x`")))
(DTypeSig true "bangOnBoolHelp" (TyCon "String"))
(DFunDef false "bangOnBoolHelp" () (ELit (LString "use `not x`; `!x` reads a `Ref` cell, so it needs a `Ref a`, not a `Bool`")))
(DTypeSig true "contraRowMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))))
(DFunDef false "contraRowMsg" ((PVar "here") (PVar "le") (PVar "la") (PVar "extras")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a function whose parameter admits only <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "la")))) (ELit (LString "> is used where one admitting <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "le")))) (ELit (LString "> is expected, so a caller could pass an argument performing <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "extras")))) (ELit (LString ">; declare that parameter with <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "le")))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "performed one"))) (EVar "extras")) (ELit (LString "admitted one"))) (EVar "la")))) (ELit (LString ""))))
(DTypeSig true "lambdaWhereValueMsg" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lambdaWhereValueMsg" ((PVar "names") (PVar "count") (PVar "tyName")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: this lambda takes ")) (EApp (EVar "$core.display") (EApp (EVar "parameterCount") (EVar "count")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "namedParameters") (EVar "names")))) (ELit (LString ", but the type expected here is "))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString ", which is not a function"))))
(DTypeSig false "parameterCount" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "parameterCount" ((PLit (LInt 1))) (ELit (LString "1 parameter")))
(DFunDef false "parameterCount" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " parameters"))))
(DTypeSig false "namedParameters" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))
(DFunDef false "namedParameters" ((PCon "Some" (PVar "names"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "names"))))) (ELit (LString ")"))))
(DFunDef false "namedParameters" ((PCon "None")) (ELit (LString "")))
(DTypeSig true "lambdaCallMeantHelp" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "lambdaCallMeantHelp" ((PVar "f") (PVar "params")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` is a function in scope, and here it is the lambda's first parameter; to call `"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` with a lambda, put the lambda in parentheses: `"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "params")))) (ELit (LString " => ...)`"))))
(DTypeSig true "notAFunctionMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "notAFunctionMsg" ((PVar "tyName")) (EApp (EApp (EVar "notAFunctionMsgFor") (EVar "None")) (EVar "tyName")))
(DTypeSig true "notAFunctionMsgFor" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notAFunctionMsgFor" ((PCon "Some" (PVar "name")) (PVar "tyName")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has type "))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString " and is not a function; it cannot be applied to an argument"))))
(DFunDef false "notAFunctionMsgFor" ((PCon "None") (PVar "tyName")) (EBinOp "++" (EBinOp "++" (ELit (LString "this expression has type ")) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString " and is not a function; it cannot be applied to an argument"))))
(DTypeSig true "wordOperatorHint" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "wordOperatorHint" ((PLit (LString "and"))) (EApp (EVar "Some") (ELit (LString "`and` is not an operator; write `a && b`"))))
(DFunDef false "wordOperatorHint" ((PLit (LString "or"))) (EApp (EVar "Some") (ELit (LString "`or` is not an operator; write `a || b`"))))
(DFunDef false "wordOperatorHint" (PWild) (EVar "None"))
(DTypeSig true "notAFunctionHint" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "notAFunctionHint" ((PCon "Some" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a value, not a function; remove the argument"))))
(DFunDef false "notAFunctionHint" ((PCon "None")) (ELit (LString "this is a value, not a function; remove the argument")))
(DTypeSig true "overAppliedMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "overAppliedMsg" ((PVar "name") (PVar "takes") (PVar "applied")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes "))) (EApp (EVar "$core.display") (EApp (EVar "argumentCount") (EVar "takes")))) (ELit (LString " but is applied to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "applied")))) (ELit (LString ""))))
(DTypeSig true "joinedStatementText" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "joinedStatementText" ((PVar "name") (PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " is read as one more argument, since inside brackets a new line begins no statement; end a line with the `=>` of the lambda and indent its body below, or move the statements to a function of their own"))))
(DTypeSig true "calleeSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "calleeSpelling" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "setRefName")) (ELit (LString "setRef")) (EVar "n")))
(DTypeSig false "calleeLabel" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "calleeLabel" ((PCon "Some" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "calleeLabel" ((PCon "None")) (ELit (LString "this function")))
(DTypeSig true "containerArgMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "containerArgMsg" ((PVar "fn") (PVar "argTy")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "calleeLabel") (EVar "fn")))) (ELit (LString " expects a container such as `List` here but got `"))) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DTypeSig true "containerArgHint" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "containerArgHint" ((PCon "Some" (PLit (LString "length"))) (PLit (LString "String"))) (ELit (LString "a string's length is the `string` module's own `length`: write `import string as S`, then `S.length`")))
(DFunDef false "containerArgHint" ((PCon "Some" (PLit (LString "isEmpty"))) (PLit (LString "String"))) (ELit (LString "a string is empty when it equals `\"\"`, so compare it: `s == \"\"`")))
(DFunDef false "containerArgHint" (PWild (PLit (LString "String"))) (EVar "stringCharsHelp"))
(DFunDef false "containerArgHint" (PWild (PLit (LString "Bytes"))) (ELit (LString "convert the `Bytes` to an `Array` of its bytes with `bytes.toArray` first")))
(DFunDef false "containerArgHint" (PWild (PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "convert the `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "` to a `List` first"))))
(DTypeSig true "doBindArgMsg" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "doBindArgMsg" ((PCon "True") (PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "this `defer` block needs a `DeferredThenable` value here, such as `Async`, but got `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DFunDef false "doBindArgMsg" ((PCon "False") (PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "this `do` block needs a `Thenable` value here, such as `Option` or `Result`, but got `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DTypeSig true "doBindArgHint" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "doBindArgHint" ((PCon "True") (PLit (LString "Unit"))) (ELit (LString "in an `Async` block, `liftIO (() => …)` of `async` makes a statement of an action that returns `Unit`; in any `defer` block it can be written `let _ = …`")))
(DFunDef false "doBindArgHint" ((PCon "False") (PLit (LString "Unit"))) (ELit (LString "a `Unit` statement belongs in a plain block, and inside a `do` block it is written `let _ = …`")))
(DFunDef false "doBindArgHint" (PWild (PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "bind a plain `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "` with `let` instead of `<-`"))))
(DTypeSig true "plainDoHelp" (TyCon "String"))
(DFunDef false "plainDoHelp" () (ELit (LString "no statement of this block is a `Thenable`, and a plain block runs its statements in order: write one, without the `do`")))
(DTypeSig true "thenableArgMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "thenableArgMsg" ((PVar "fn") (PVar "argTy")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "calleeLabel") (EVar "fn")))) (ELit (LString " needs a `Thenable` value here, such as an action, `Option` or `Result`, but got `"))) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DTypeSig true "thenableArgHint" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "thenableArgHint" ((PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "pass a `Thenable` value (for example `Some x` or `Ok x`) instead of the plain `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DTypeSig false "renderCallArg" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "renderCallArg" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "renderCallArg") (EVar "e")))
(DFunDef false "renderCallArg" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "renderCallArg") (EVar "e")))
(DFunDef false "renderCallArg" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "renderCallArg" ((PCon "EWideLit" PWild PWild PWild (PVar "lx"))) (EApp (EVar "Some") (EVar "lx")))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LInt" (PVar "n")))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LBool" (PCon "True")))) (EApp (EVar "Some") (ELit (LString "True"))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LBool" (PCon "False")))) (EApp (EVar "Some") (ELit (LString "False"))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EVar "s")) (ELit (LString "\"")))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LChar" (PVar "c")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EVar "c")) (ELit (LString "'")))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LByte" (PVar "n")))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "renderCallArg" ((PCon "EVar" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "renderCallArg" ((PCon "ERef" (PVar "n") PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "renderCallArg" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "renderCallArg" ((PCon "EDictAt" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "renderCallArg" ((PCon "EUnOp" (PLit (LString "-")) (PVar "e") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "-")) (EVar "$sec$s")))) (EApp (EVar "renderCallArg") (EVar "e"))))
(DFunDef false "renderCallArg" ((POr (PCon "ELit" PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "EDoOrigin" PWild PWild))) (EVar "None"))
(DTypeSig true "renderCallArgs" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderCallArgs" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "renderCallArgs" ((PCons (PVar "e") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "renderCallArg") (EVar "e"))) (ELam ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "s") (EVar "$sec$s")))) (EApp (EVar "renderCallArgs") (EVar "rest"))))))
(DTypeSig true "nonExhaustiveMatchWarning" (TyCon "String"))
(DFunDef false "nonExhaustiveMatchWarning" () (ELit (LString "Warning: the arms of this match overlap in too many ways to check that they cover every value")))
(DTypeSig true "binderNonExhaustiveMsg" (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "binderNonExhaustiveMsg" ((PVar "ty") (PVar "witness")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: refutable binding pattern")) (EApp (EVar "$core.display") (EApp (EVar "tyOfMsg") (EVar "ty")))) (ELit (LString ": missing `"))) (EApp (EVar "$core.display") (EVar "witness"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "handle `")) (EApp (EVar "$core.display") (EVar "witness"))) (ELit (LString "` with a `match` or an `if let` instead of binding the pattern directly")))))
(DTypeSig true "unreachableArmWarning" (TyCon "String"))
(DFunDef false "unreachableArmWarning" () (ELit (LString "Warning: unreachable match arm; an earlier arm already covers this pattern")))
(DTypeSig true "unreachableAltWarning" (TyFun (TyCon "DeadAlt") (TyCon "String")))
(DFunDef false "unreachableAltWarning" ((PCon "DeadAlt" (PVar "nested") (PVar "k"))) (EBlock (DoLet false false (PVar "which") (EIf (EVar "nested") (ELit (LString "nested or-pattern")) (ELit (LString "or-pattern")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: unreachable ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " alternative "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "; earlier arms or alternatives already cover it"))))))
(DTypeSig true "tyOfMsg" (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyCon "String")))
(DFunDef false "tyOfMsg" ((PCon "None")) (ELit (LString "")))
(DFunDef false "tyOfMsg" ((PCon "Some" (PVar "k"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "tabKeyName") (EVar "k"))) (DoExpr (EIf (EApp (EVar "isTupleTyName") (EVar "t")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " on `")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`")))))))
(DTypeSig false "isTupleTyName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleTyName" ((PVar "t")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "stringLength") (EVar "t")) (ELit (LInt 7))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 7))) (EVar "t")) (ELit (LString "__tuple")))))
(DTypeSig true "existentialEscapeMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "existentialEscapeMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the existential authority `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EVar "name")))) (ELit (LString "` escapes the arm or clause that opened it; consume the value inside it, or return it repacked in its existential constructor"))))
(DTypeSig true "openedGoalMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "openedGoalMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "this call is at the existential authority `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EVar "name")))) (ELit (LString "`, and which instance it uses is left to the callers of the enclosing binding, which cannot name that authority; fix the types that choose the instance inside the arm or clause that opened it"))))
(DTypeSig true "closedVariableMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "closedVariableMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the type settled here gives a value defined outside the enclosing binding a type that names ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString "a variable"))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "name")))) (ELit (LString " that binding leaves to its callers, and that value has one type; fix the types of this expression inside the binding, or return the value instead of storing it"))))
(DTypeSig true "partialExistentialUpdateMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "partialExistentialUpdateMsg" ((PVar "rname") (PVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "updating `")) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "` replaces a field under an existential authority binder, but the binder's fields "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "names")))) (ELit (LString " must change together; replace them all, or rebuild the record"))))
(DTypeSig true "existentialFieldReadMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "existentialFieldReadMsg" ((PVar "rname") (PVar "fname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the type of field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` takes an authority that `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "` hides, and reading a field does not open it; match on the value instead: `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString " } => …`"))))
(DTypeSig true "letRecNonFunctionMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "letRecNonFunctionMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "name")) (ELit (LString "` is bound by `let rec` but its right-hand side is not a function"))))
(DTypeSig true "localCyclicValueMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "localCyclicValueMsg" ((PVar "name") (PVar "path") (PVar "others")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` evaluates itself while it is bound, through `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " -> "))) (EVar "path")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "alsoCyclic") (EVar "others")))) (ELit (LString "; a local value is computed once, after the bindings it depends on, so it cannot depend on itself. Make it a function, `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = ...`, or move the recursive reference under a `defer` block or a lambda that computing `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` does not call"))))
(DTypeSig true "ambiguousShadowHelp" (TyCon "String"))
(DFunDef false "ambiguousShadowHelp" () (ELit (LString "bring only one of those interfaces into scope by importing the other module without naming its interface, or rename one of the methods")))
(DTypeSig true "shadowIfaceLabel" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "shadowIfaceLabel" ((PVar "ir")) (EMatch (EFieldAccess (EVar "ir") "irOrigin") (arm (PCon "OriginModule" (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "ir") "irName"))) (ELit (LString "` (from `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`)")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "ir") "irName"))) (ELit (LString "`"))))))
(DTypeSig true "implHeadIndexMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implHeadIndexMsg" ((PVar "head") (PVar "written")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl head `")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` writes an `Authority` index, but an instance is chosen by the type's head and covers every index; write a name in the slot instead of `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))))
(DTypeSig true "implHeadQualifierMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "implHeadQualifierMsg" ((PVar "written")) (EBinOp "++" (EBinOp "++" (ELit (LString "impl head writes `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`, but an instance is chosen by the type's shape and states no authority: it holds at the unqualified type, where a qualified value is used with its qualifier forgotten; write the type without the qualifier"))))
(DTypeSig true "cohOverlapMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "cohOverlapMsg" ((PVar "iface") (PVar "xs") (PVar "ys")) (EMatch (EApp (EApp (EVar "cohPpPair") (EVar "xs")) (EVar "ys")) (arm (PTuple (PVar "s1") (PVar "s2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " can match the same type; make them disjoint or wrap one type in a newtype"))))))
(DTypeSig true "cohPreludeOverlapMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "cohPreludeOverlapMsg" ((PVar "iface") (PVar "xs") (PVar "ys")) (EMatch (EApp (EApp (EVar "cohPpPair") (EVar "xs")) (EVar "ys")) (arm (PTuple (PVar "s1") (PVar "s2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " and the prelude's "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " can match the same type; the prelude's impl cannot be replaced, so wrap the type in a newtype and implement "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for that"))))))
(DTypeSig true "cohIncomparableHelp" (TyCon "String"))
(DFunDef false "cohIncomparableHelp" () (ELit (LString "add an impl at the two heads' common instance so it is more specific than both, or make the two heads disjoint")))
(DTypeSig true "cohCrossModuleMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "cohCrossModuleMsg" ((PVar "iface") (PVar "mid1") (PVar "mid2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "conflicting `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: defined in both `"))) (EApp (EVar "$core.display") (EVar "mid2"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "mid1"))) (ELit (LString "`"))))
(DTypeSig true "cohUnrelatedMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "cohUnrelatedMsg" ((PVar "iface") (PVar "xs") (PVar "ys") (PVar "mid1") (PVar "mid2")) (EMatch (EApp (EApp (EVar "cohPpPair") (EVar "xs")) (EVar "ys")) (arm (PTuple (PVar "s1") (PVar "s2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " (defined in `"))) (EApp (EVar "$core.display") (EVar "mid2"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "mid1"))) (ELit (LString "`): neither "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " nor "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " is more specific than the other, and neither module imports the other, so each would pick its own impl for a type both match; import one module from the other and add an impl at the two heads' common instance there, or make the two heads disjoint"))))))
(DTypeSig true "superContextUndeclaredMsg" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "superContextUndeclaredMsg" ((PVar "subject") (PVar "derived") (PVar "superGoal") (PVar "pred") (PVar "predBare")) (EIf (EVar "derived") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` (derived) must provide its superinterface `"))) (EApp (EVar "$core.display") (EVar "superGoal"))) (ELit (LString "`, whose instance requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which the derived impl does not declare; a `deriving` clause takes no `requires`, so write the impl by hand with `requires "))) (EApp (EVar "$core.display") (EVar "predBare"))) (ELit (LString "`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` must provide its superinterface `"))) (EApp (EVar "$core.display") (EVar "superGoal"))) (ELit (LString "`, whose instance requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which the impl does not declare; add `requires "))) (EApp (EVar "$core.display") (EVar "predBare"))) (ELit (LString "` to the impl"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "superContextNoImplMsg" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "superContextNoImplMsg" ((PVar "subject") (PVar "derived") (PVar "superGoal") (PVar "pred") (PVar "predBare")) (EIf (EVar "derived") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` (derived) must provide its superinterface `"))) (EApp (EVar "$core.display") (EVar "superGoal"))) (ELit (LString "`, whose instance requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, and no impl provides it; add `impl "))) (EApp (EVar "$core.display") (EVar "predBare"))) (ELit (LString "`, and write the derived impl by hand if its `requires` must change"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` must provide its superinterface `"))) (EApp (EVar "$core.display") (EVar "superGoal"))) (ELit (LString "`, whose instance requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, and no impl provides it; add `impl "))) (EApp (EVar "$core.display") (EVar "predBare"))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "missingImplMethodMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "missingImplMethodMsg" ((PVar "iface") (PVar "tys") (PVar "methods")) (EBlock (DoLet false false (PTuple (PVar "noun") (PVar "them")) (EMatch (EVar "methods") (arm (PList (PVar "method")) () (ETuple (ELit (LString "method")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "`"))))) (arm PWild () (ETuple (ELit (LString "methods")) (ELit (LString "them")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "tys"))))) (ELit (LString "` is missing the "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "methods")))) (ELit (LString "; define "))) (EApp (EVar "$core.display") (EVar "them"))) (ELit (LString " in the impl"))))))
(DTypeSig true "ordinalSentinelMsg" (TyCon "String"))
(DFunDef false "ordinalSentinelMsg" () (ELit (LString "internal error: this module was checked with an unknown module ordinal, so the checks that read what is in scope for a module (written-type kinds, graded impl heads, coherence, interface cycles, phantom methods, superinterface existence) cannot say what is in scope here. This is a compiler bug, not a problem with this program — please report it. Those checks may be incomplete")))
(DTypeSig true "cyclicSuperIfaceMsg" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "cyclicSuperIfaceMsg" ((PVar "path")) (EBinOp "++" (ELit (LString "cyclic superinterface: ")) (EApp (EApp (EVar "joinWith") (ELit (LString " requires "))) (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "path")))))
(DTypeSig true "ambiguousOverlapMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "String")))))
(DFunDef false "ambiguousOverlapMsg" ((PVar "iface") (PVar "goals") (PVar "heads")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous instance for `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: the goal `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "goals")))) (ELit (LString "` matches "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EApp (EApp (EVar "map") (EApp (EVar "headLabel") (EVar "iface"))) (EVar "heads"))))) (ELit (LString ", and "))) (EApp (EVar "$core.display") (EApp (EVar "noMinimumClause") (EApp (EVar "listLen") (EVar "heads"))))) (ELit (LString "; make them disjoint, or annotate this expression with a type only one of them matches"))))
(DTypeSig false "noMinimumClause" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "noMinimumClause" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 2))) (ELit (LString "neither is more specific than the other")) (EIf (EVar "otherwise") (ELit (LString "none of them is more specific than all the others")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "joinAnd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinAnd" ((PList)) (ELit (LString "")))
(DFunDef false "joinAnd" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinAnd" ((PList (PVar "x") (PVar "y"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ""))))
(DFunDef false "joinAnd" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "headLabel" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String"))))
(DFunDef false "headLabel" ((PVar "iface") (PVar "tys")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppHeadArg")) (EVar "tys"))))) (ELit (LString "`"))))
(DTypeSig false "ppHeadArg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppHeadArg" ((PAs "t" (POr (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild)))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ")"))))
(DFunDef false "ppHeadArg" ((PVar "t")) (EApp (EVar "ppTyAtom") (EVar "t")))
(DTypeSig true "ambiguousImplMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ambiguousImplMsg" ((PVar "iface")) (EApp (EApp (EVar "ambiguousAmongMsg") (EVar "iface")) (EListLit)))
(DTypeSig false "ambiguousAmongMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "String"))))
(DFunDef false "ambiguousAmongMsg" ((PVar "iface") (PVar "heads")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous instance for `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: the type here does not determine "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "whichImpl") (EVar "iface")) (EVar "heads")))) (ELit (LString "; add a type annotation"))))
(DTypeSig false "whichImpl" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "String"))))
(DFunDef false "whichImpl" ((PVar "iface") (PVar "heads")) (EMatch (EApp (EApp (EVar "map") (EApp (EVar "headLabel") (EVar "iface"))) (EVar "heads")) (arm (PList (PVar "a") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "whether ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " applies")))) (arm (PList (PVar "a") (PVar "b") (PVar "c")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "which of ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " applies")))) (arm PWild () (ELit (LString "which impl applies")))))
(DTypeSig false "ambiguousGoalMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ambiguousGoalMsg" ((PVar "goal") (PVar "open") (PVar "which")) (EBlock (DoLet false false (PVar "named") (EApp (EVar "joinAnd") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "`"))))) (EVar "open")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous instance for `")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`: nothing here fixes "))) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ", so the type does not determine "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString "; add a type annotation"))))))
(DTypeSig true "boundaryAmbiguityMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "String"))))))
(DFunDef false "boundaryAmbiguityMsg" ((PVar "iface") (PVar "args") (PVar "ids") (PVar "heads")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isUnboundTvar") (EVar "a"))))) (EVar "args")))) (EApp (EApp (EVar "ambiguousAmongMsg") (EVar "iface")) (EVar "heads")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3)))) (EVar "args"))) (DoLet false false (PVar "open") (EApp (EVar "dedup") (EApp (EApp (EVar "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "typeNameOf") (EVar "i")) (EFieldAccess (EVar "ctx") "value")))) (EVar "ids")))) (DoExpr (EApp (EApp (EApp (EVar "ambiguousGoalMsg") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "iface") (EVar "shown")))) (EVar "open")) (EApp (EApp (EVar "whichImpl") (EVar "iface")) (EVar "heads"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sigVarGoalMsg" (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))))))
(DFunDef false "sigVarGoalMsg" ((PVar "binder") (PVar "sigTvMaps") (PVar "sigVarIds") (PVar "iface") (PVar "hasOpen") (PVar "args")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "flatMap") (EApp (EVar "sigVarOwner") (EVar "sigTvMaps"))) (EApp (EVar "dedupI") (EVar "sigVarIds")))) (DoLet false false (PVar "named") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "owners"))) (DoLet false false (PVar "pred") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EVar "named")))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args"))))) (ELit (LString "")))) (DoLet false false (PVar "vars") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EVar "map") (ELam ((PVar "owner")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EApp (EVar "snd") (EVar "owner"))))) (ELit (LString "`"))))) (EVar "owners")))) (DoLet false false (PVar "orContext") (EIf (EVar "hasOpen") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " or add `")) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>`"))))) (DoExpr (EMatch (EVar "binder") (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EBlock (DoLet false false (PVar "member") (EMatch (EVar "owners") (arm (PCons (PTuple (PVar "m") PWild) PWild) () (EVar "m")) (arm (PList) () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the body of `")) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its signature does not declare and which only a specific "))) (EApp (EVar "$core.display") (EVar "vars"))) (ELit (LString " satisfies; write that type in the signature"))) (EApp (EVar "$core.display") (EVar "orContext"))) (ELit (LString "")))))) (arm (PCon "DeclaredByAnnotation" PWild) () (EBlock (DoLet false false (PVar "written") (EMatch (EVar "sigTvMaps") (arm (PCons (PTuple PWild (PVar "ty") PWild) PWild) () (EApp (EVar "ppTy") (EVar "ty"))) (arm (PList) () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this expression requires `")) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its annotation `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` does not declare and which only a specific "))) (EApp (EVar "$core.display") (EVar "vars"))) (ELit (LString " satisfies; write that type in the annotation"))) (EApp (EVar "$core.display") (EVar "orContext"))) (ELit (LString ""))))))))))
(DTypeSig false "sigVarOwner" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "sigVarOwner" ((PList) PWild) (EListLit))
(DFunDef false "sigVarOwner" ((PCons (PTuple (PVar "m") PWild (PVar "tvs")) (PVar "rest")) (PVar "id")) (EMatch (EApp (EApp (EVar "findTvName") (EVar "id")) (EVar "tvs")) (arm (PCon "Some" (PVar "n")) () (EListLit (ETuple (EVar "m") (ETuple (EVar "id") (EVar "n"))))) (arm (PCon "None") () (EApp (EApp (EVar "sigVarOwner") (EVar "rest")) (EVar "id")))))
(DTypeSig true "methodBodySubject" (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "methodBodySubject" ((PCon "ImplBody" PWild) (PVar "iface") (PVar "mname")) (EApp (EApp (EVar "implSubject") (EVar "iface")) (EVar "mname")))
(DFunDef false "methodBodySubject" ((PCon "DefaultBody") (PVar "iface") (PVar "mname")) (EApp (EApp (EVar "defaultSubject") (EVar "iface")) (EVar "mname")))
(DTypeSig true "methodBodyLaunderMsg" (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))))
(DFunDef false "methodBodyLaunderMsg" ((PCon "ImplBody" PWild) (PVar "iface") (PVar "mname") (PVar "escaping")) (EApp (EApp (EApp (EVar "effectLaunderMsg") (EVar "iface")) (EVar "mname")) (EVar "escaping")))
(DFunDef false "methodBodyLaunderMsg" ((PCon "DefaultBody") (PVar "iface") (PVar "mname") (PVar "escaping")) (EApp (EApp (EVar "defaultEffectLaunderMsg") (EApp (EApp (EVar "defaultSubject") (EVar "iface")) (EVar "mname"))) (EVar "escaping")))
(DTypeSig false "effectLaunderMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "effectLaunderMsg" ((PVar "iface") (PVar "mname") (PVar "escaping")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect laundering in impl of `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: the body performs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString ">, which no argument sources and the method's row does not declare; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString "> in the method's row, or perform it through an argument"))))
(DTypeSig true "aliasesHeadRowMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "aliasesHeadRowMsg" ((PVar "subject") (PVar "mty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " identifies a method effect variable with the instance head's own effect-row parameter, which the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` keeps distinct; keep the method's effect variable independent of the head's"))))
(DTypeSig false "implSubject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implSubject" ((PVar "iface") (PVar "mname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl of `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`"))))
(DTypeSig false "defaultSubject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defaultSubject" ((PVar "iface") (PVar "mname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "default body of `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`"))))
(DTypeSig true "narrowsImplHeadMsg" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "narrowsImplHeadMsg" ((PVar "subject") (PTuple (PVar "types") (PVar "rows")) (PVar "head")) (EBlock (DoLet false false (PVar "narrowed") (EBinOp "++" (EVar "types") (EVar "rows"))) (DoLet false false (PTuple (PVar "kind") (PVar "instance")) (EMatch (ETuple (EVar "types") (EVar "rows")) (arm (PTuple PWild (PList)) () (ETuple (ELit (LString "type ")) (ELit (LString "type")))) (arm (PTuple (PList) PWild) () (ETuple (ELit (LString "effect ")) (ELit (LString "effect row")))) (arm PWild () (ETuple (ELit (LString "")) (ELit (LString "type and effect row")))))) (DoLet false false (PVar "place") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "narrowed")) (ELit (LInt 1))) (ELit (LString "its")) (ELit (LString "their")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " fixes the instance-head "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "tyVarNoun") (EVar "narrowed")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "narrowed")))) (ELit (LString ", but the impl is declared for every "))) (EApp (EVar "$core.display") (EVar "instance"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " place; narrow the head to `"))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "`, or make the body parametric in "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "narrowed")))) (ELit (LString ""))))))
(DTypeSig true "indexEagerMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "indexEagerMsg" ((PVar "subject") (PVar "evar")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " performs the effect variable <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> at call time, but the signature charges <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> only in a result index, `f "))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString " ...`; defer it under the container's own <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> thunk, or charge the method's arrow, `-> <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> ...`"))))
(DTypeSig false "tyVarNoun" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "tyVarNoun" ((PList PWild)) (ELit (LString "variable")))
(DFunDef false "tyVarNoun" (PWild) (ELit (LString "variables")))
(DTypeSig true "pinsTyvarMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "pinsTyvarMsg" ((PVar "subject") (PVar "mty") (PVar "pinned")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " pins the method's quantified type "))) (EApp (EVar "$core.display") (EApp (EVar "tyVarNoun") (EVar "pinned")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "pinned")))) (ELit (LString ", which the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` leaves to the caller; make the body parametric in "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "pinned")))) (ELit (LString ""))))
(DTypeSig true "uncoveredGoalMsg" (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))))
(DFunDef false "uncoveredGoalMsg" ((PVar "binder") (PVar "varMaps") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "flatMap") (EApp (EVar "sigVarOwner") (EVar "varMaps"))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "owners"))))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args"))) (DoLet false false (PVar "pred") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "iface") (EVar "rendered")))) (DoExpr (EMatch (EVar "binder") (arm (PCon "DeclaredBySignature") () (EBlock (DoLet false false (PVar "member") (EMatch (EVar "owners") (arm (PCons (PTuple (PVar "m") PWild) PWild) () (EVar "m")) (arm (PList) () (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "lowerTypeNote") (EVar "rendered")) (arm (PLit (LString "")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the body of `")) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its signature does not declare; add `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>`")))) (arm (PVar "note") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the body of `")) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its signature does not declare"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))))))) (arm (PCon "DeclaredByAnnotation" PWild) () (EBlock (DoLet false false (PVar "written") (EMatch (EVar "varMaps") (arm (PCons (PTuple PWild (PVar "ty") PWild) PWild) () (EApp (EVar "ppTy") (EVar "ty"))) (arm (PList) () (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "lowerTypeNote") (EVar "rendered")) (arm (PLit (LString "")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this expression requires `")) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its annotation `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` does not declare; add `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>`")))) (arm (PVar "note") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this expression requires `")) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its annotation `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` does not declare"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))))))) (arm (PCon "DeclaredByMethod" (PVar "subject") (PVar "mty")) () (EMatch (ETuple (EApp (EApp (EVar "map") (EVar "normalize")) (EVar "args")) (EVar "rendered")) (arm (PTuple (PList (PCon "TVar" PWild)) (PList (PVar "vname"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` on the method's quantified type variable `"))) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "`, which the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` does not; add `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>` to the method's signature")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` does not; add `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>` to the method's signature"))))))))))
(DTypeSig true "undecidedGoalMsg" (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String"))))))
(DFunDef false "undecidedGoalMsg" ((PVar "binder") (PVar "varMaps") (PVar "iface") (PVar "vectors")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "flatMap") (EApp (EVar "sigVarOwner") (EVar "varMaps"))) (EApp (EVar "dedupI") (EApp (EApp (EVar "flatMap") (EApp (EVar "flatMap") (EVar "monoUnboundIds"))) (EVar "vectors"))))) (DoLet false false (PVar "subject") (EMatch (ETuple (EVar "binder") (EVar "owners")) (arm (PTuple (PCon "DeclaredByAnnotation" PWild) PWild) () (ELit (LString "this expression"))) (arm (PTuple (PCon "DeclaredByMethod" (PVar "subject") PWild) PWild) () (EVar "subject")) (arm (PTuple (PCon "DeclaredBySignature") (PCons (PTuple (PVar "member") PWild) PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "the body of `")) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "`")))) (arm (PTuple (PCon "DeclaredBySignature") (PList)) () (ELit (LString "the body"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "undecidedPredicateMsg") (EVar "subject")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "owners"))) (EVar "iface")) (EVar "vectors")))))
(DTypeSig true "undecidedPredicateMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String"))))))
(DFunDef false "undecidedPredicateMsg" ((PVar "subject") (PVar "named") (PVar "iface") (PVar "vectors")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EVar "named")))) (DoLet false false (PVar "fresh") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "rendered") (ELam ((PVar "args")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "iface") (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "names")) (EVar "fresh")) (ELit (LInt 3))) (EVar "args")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " can be answered by "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and by "))) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "rendered") (EVar "v")))) (ELit (LString "`"))))) (EVar "vectors"))))) (ELit (LString ", which differ only in an effect row or an authority, and nothing here says which one is meant; state only one of them, or give the value a type that writes that row or authority out"))))))
(DTypeSig true "undeclaredImplPrerequisiteMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "undeclaredImplPrerequisiteMsg" ((PVar "subject") (PVar "oiface") (PVar "vname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "oiface"))) (ELit (LString "` on the instance-head type variable `"))) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "`, which the impl does not declare; add `requires "))) (EApp (EVar "$core.display") (EVar "oiface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "` to the impl"))))
(DTypeSig true "implGoalFixesHeadMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "implGoalFixesHeadMsg" ((PVar "subject") (PVar "pred") (PVar "fixed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which fixes the instance-head type "))) (EApp (EVar "$core.display") (EApp (EVar "tyVarNoun") (EVar "fixed")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "fixed")))) (ELit (LString "; make the body parametric in "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "fixed")))) (ELit (LString ""))))
(DTypeSig true "undeclaredImplPredicateMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "undeclaredImplPredicateMsg" ((PVar "subject") (PVar "pred")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "` on the instance head's type variables, which the impl does not declare; add `requires "))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "` to the impl"))))
(DTypeSig true "collapsesTyvarsMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "collapsesTyvarsMsg" ((PVar "subject") (PVar "mty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " identifies quantified type variables that the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` keeps distinct; keep them independent in the body"))))
(DTypeSig false "defaultEffectLaunderMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))
(DFunDef false "defaultEffectLaunderMsg" ((PVar "subject") (PVar "escaping")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " launders an effect: the body performs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString ">, which no argument sources and the method's row does not declare; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString "> in the method's row, or perform it through an argument"))))
(DTypeSig true "collapsesEffvarsMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "collapsesEffvarsMsg" ((PVar "subject") (PVar "mty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " identifies effect variables that the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` keeps distinct; keep the body's effects on the variable the signature declares at each position"))))
(DTypeSig true "effVarLaunderMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "effVarLaunderMsg" ((PVar "subject") (PVar "evar") (PVar "escaping")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " launders an effect: the body performs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString "> inside the effect variable <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> at a position whose declared row does not include it; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString "> at that position, or perform it through an argument"))))
(DTypeSig true "effectEscapeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))))
(DFunDef false "effectEscapeMsg" ((PVar "here") (PVar "name") (PVar "declared") (PVar "tail") (PVar "extras")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` performs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "extras")))) (ELit (LString "> but its signature allows only "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderDeclaredRow") (EVar "declared")) (EVar "tail")))) (ELit (LString "; add <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "extras")))) (ELit (LString "> to the declared row"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "performed one"))) (EVar "extras")) (ELit (LString "allowed one"))) (EVar "declared")))) (ELit (LString ""))))
(DTypeSig true "signatureRowHelp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))))))
(DFunDef false "signatureRowHelp" (PWild (PVar "name") (PList) (PVar "extras") (PCon "None") (PCon "Some" (PTuple (PVar "head") (PVar "row")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature declares no effects before its result: `"))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString "` is what running the `"))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` performs, and `<"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString ">` is performed while making it; write `<"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString ">` before the result type, or "))) (EApp (EVar "$core.display") (EApp (EVar "insideText") (EVar "head")))) (ELit (LString ", or leave the signature off"))))
(DFunDef false "signatureRowHelp" (PWild (PVar "name") (PList) (PVar "extras") (PCon "None") (PCon "None")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature declares no effects; write `<"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString ">` before its result type, or leave the signature off"))))
(DFunDef false "signatureRowHelp" (PWild (PVar "name") (PList) (PVar "extras") (PCon "Some" (PVar "row")) PWild) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature declares no effects; write `<"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString ">` before its result type, `| "))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString "` for what an argument it runs performs, or leave the signature off"))))
(DFunDef false "signatureRowHelp" ((PVar "here") (PVar "name") (PVar "declared") (PVar "extras") PWild PWild) (EMatch (EApp (EApp (EVar "sharedLabel") (EVar "extras")) (EVar "declared")) (arm (PCon "Some" (PTuple PWild (PVar "y"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "y")))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature is the one from "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "labelOriginPhrase") (EVar "here")) (EVar "y")))) (ELit (LString "; leave the signature off, or move `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` to a module where `"))) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "y")))) (ELit (LString "` is the performed one")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature declares <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "declared")))) (ELit (LString ">, and a signature names every effect its body performs"))))))
(DTypeSig false "insideText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "insideText" ((PLit (LString "Async"))) (ELit (LString "make the call a step of the `Async`, as in `liftIO (_ => ...)`")))
(DFunDef false "insideText" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString "make the call inside the `")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "`"))))
(DTypeSig true "unknownValueClause" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))
(DFunDef false "unknownValueClause" ((PVar "extras") (PVar "declared")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EVar "filterList") (EBinOp "<<" (EVar "authIsTop") (EVar "atomAuth"))) (EVar "extras"))) (DoLet false false (PVar "bounded") (EApp (EApp (EVar "find") (ELam ((PVar "y")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "y")))) (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EBinOp "==" (EApp (EVar "atomKey") (EVar "x")) (EApp (EVar "atomKey") (EVar "y"))))) (EVar "whole"))))) (EVar "declared"))) (DoExpr (EMatch (EVar "bounded") (arm (PCon "Some" (PVar "y")) ((GBool (EApp (EApp (EVar "any") (EVar "isStarPattern")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "authConsts") (EApp (EVar "atomAuth") (EVar "y"))))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EListLit (EVar "y"))))) (ELit (LString "` holds every text but the empty one, so write `"))) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "y")))) (ELit (LString "` with no parameter for a value of no known authority")))) (arm (PCon "Some" (PVar "y")) () (EBlock (DoLet false false (PVar "atom") (EApp (EVar "renderAtoms") (EListLit (EVar "y")))) (DoLet false false (PVar "example") (EIf (EApp (EApp (EVar "S.contains") (ELit (LString ", "))) (EVar "atom")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", as in `name : String @(")) (EApp (EVar "$core.display") (EVar "atom"))) (ELit (LString ")`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "; a bound is kept only where the value is known: write it as a literal in the call, or sign the name that holds it")) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString "")))))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig true "hostLabelHiddenHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "hostLabelHiddenHelp" ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the language's own `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` can be written only in a module that neither declares nor imports another `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig true "renderDeclaredRow" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderDeclaredRow" ((PVar "declared") (PList)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "declared")))) (ELit (LString ">"))))
(DFunDef false "renderDeclaredRow" ((PList) (PVar "tails")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))) (ELit (LString ">"))))
(DFunDef false "renderDeclaredRow" ((PVar "declared") (PVar "tails")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "declared")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))) (ELit (LString ">"))))
(DTypeSig true "sigOverExpansiveMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))))
(DFunDef false "sigOverExpansiveMsg" ((PVar "name") (PVar "ty") (PVar "evaluated")) (EBlock (DoLet false false (PVar "why") (EMatch (EVar "evaluated") (arm (PCon "Some" (PVar "ref")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ": `")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` is evaluated once, at the instance its type selects, and every use of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` shares the result")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is polymorphic (`"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "`) but its body is not a value, so it cannot be generalized"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "; give `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` a parameter or declare a monomorphic type"))))))
(DTypeSig true "contextOverExpansiveMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "contextOverExpansiveMsg" ((PVar "name") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` writes a context (`"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "`), so each use passes it a dictionary, but its body is not a value and is evaluated once; leave the context out of the signature or give `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` a parameter"))))
(DTypeSig true "mainContextMsg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "mainContextMsg" ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `main` writes a context (`")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "`), but nothing passes `main` a dictionary; leave the context out of the signature"))))
(DTypeSig true "sigTooGeneralMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "sigTooGeneralMsg" ((PVar "name") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is more general than its body: `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "` claims type variables that inference makes the same type"))))
(DTypeSig true "groundedSigVarMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "groundedSigVarMsg" ((PVar "vname") (PVar "name") (PVar "actual")) (EMatch (EApp (EVar "lowerTypeNote") (EListLit (EVar "vname"))) (arm (PLit (LString "")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "` in the signature of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` must remain universal, but the body requires `"))) (EApp (EVar "$core.display") (EVar "actual"))) (ELit (LString "`; write that type in the signature or make the body work for every `"))) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "`")))) (arm (PVar "note") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "` in the signature of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` must remain universal, but the body requires `"))) (EApp (EVar "$core.display") (EVar "actual"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))))
(DTypeSig true "siblingSharedSigVarMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "siblingSharedSigVarMsg" ((PVar "vname") (PVar "name") (PVar "sibling")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "` in the signature of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` must remain universal, but the zero-argument sibling `"))) (EApp (EVar "$core.display") (EVar "sibling"))) (ELit (LString "` shares it and is evaluated once; give `"))) (EApp (EVar "$core.display") (EVar "sibling"))) (ELit (LString "` a parameter or declare its monomorphic type"))))
(DTypeSig true "escapedSigVarsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "escapedSigVarsMsg" ((PVar "name") (PVar "escaped")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` leaves "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "escaped")))) (ELit (LString " to its caller, but "))) (EApp (EVar "$core.display") (EApp (EVar "escapedRemedy") (EVar "escaped")))) (ELit (LString ""))))
(DTypeSig true "escapedMethodVarsMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "escapedMethodVarsMsg" ((PVar "subject") (PVar "mty") (PVar "escaped")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the declared type `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` leaves "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "escaped")))) (ELit (LString " to its caller, but the "))) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " does not: "))) (EApp (EVar "$core.display") (EApp (EVar "escapedRemedy") (EVar "escaped")))) (ELit (LString ""))))
(DTypeSig true "escapedHeadVarsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "escapedHeadVarsMsg" ((PVar "iface") (PVar "escaped")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` impl is declared for every "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "escaped")))) (ELit (LString ", but "))) (EApp (EVar "$core.display") (EApp (EVar "escapedRemedy") (EVar "escaped")))) (ELit (LString ""))))
(DTypeSig false "escapedRemedy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "escapedRemedy" ((PVar "escaped")) (EBinOp "++" (EBinOp "++" (ELit (LString "its body passes ")) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "escaped")))) (ELit (LString " to a value that is evaluated once and has one type for the whole program; give that value a parameter, or write the one type here"))))
(DTypeSig true "boxedLitPatMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxedLitPatMsg" ((PVar "tag") (PVar "lit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the literal pattern `")) (EApp (EVar "$core.display") (EVar "lit"))) (ELit (LString "` cannot match "))) (EApp (EVar "$core.display") (EIf (EApp (EVar "isI64Head") (EVar "tag")) (ELit (LString "an")) (ELit (LString "a"))))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "`; compare in a guard instead"))))
(DTypeSig true "boxedLitPatHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "boxedLitPatHelp" ((PVar "lit")) (EBinOp "++" (EBinOp "++" (ELit (LString "compare in a guard instead: `x if x == ")) (EApp (EVar "$core.display") (EVar "lit"))) (ELit (LString "`"))))
(DTypeSig true "annotationRowMsg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "annotationRowMsg" ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "the row of `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "` bounds nothing here: a row bounds the calls of a function, and the annotated expression is not one; write the row on the signature of the function around it, or annotate a function and call it"))))
(DTypeSig true "annotTooGeneralMsg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "annotTooGeneralMsg" ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "type annotation `")) (EApp (EVar "ppTy") (EVar "ty"))) (ELit (LString "` is more polymorphic than the expression: a type variable in it is a specific type, or two of its variables are the same type"))))
(DTypeSig true "ambigReexportMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ambigReexportMsg" ((PVar "n") (PVar "depId") (PVar "mids")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` imported from `"))) (EApp (EVar "$core.display") (EVar "depId"))) (ELit (LString "`: defined in both "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "mids"))))) (ELit (LString ""))))
(DTypeSig true "ambigReexportHelp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ambigReexportHelp" ((PVar "n") (PVar "depId") (PVar "mids")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "depId"))) (ELit (LString "` re-exports more than one `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`; import the definition you mean directly, as in `import "))) (EApp (EVar "$core.display") (EApp (EVar "firstMid") (EVar "mids")))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "}`"))))
(DTypeSig true "ambiguousAliasUseMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ambiguousAliasUseMsg" ((PVar "k") (PVar "n") (PVar "mids")) (EBlock (DoLet false false (PVar "through") (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "k")) (arm (PList (PVar "a") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString " through the alias `")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "`")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` is bound"))) (EApp (EVar "$core.display") (EVar "through"))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " declarations, in "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "mids"))))) (ELit (LString ", and this use does not pick one; import the one you mean from its declaring module under a member alias instead"))))))
(DTypeSig false "firstMid" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstMid" ((PCons (PVar "m") PWild)) (EVar "m"))
(DFunDef false "firstMid" ((PList)) (ELit (LString "<module>")))
(DTypeSig true "locGoalKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "locGoalKey" ((PCon "None")) (ELit (LString "")))
(DFunDef false "locGoalKey" ((PCon "Some" (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "el")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ec")))) (ELit (LString ""))))
(DTypeSig false "allDigits" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "allDigits" ((PVar "n")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 0))) (EApp (EApp (EVar "allDigitsFrom") (EApp (EVar "stringToChars") (EVar "n"))) (ELit (LInt 0)))))
(DTypeSig false "allDigitsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allDigitsFrom" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))) (EApp (EApp (EVar "allDigitsFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "backticked" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "backticked" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "`"))))
(DTypeSig true "appSpineName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "appSpineName" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appSpineName") (EVar "e")))
(DFunDef false "appSpineName" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "appSpineName") (EVar "e")))
(DFunDef false "appSpineName" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "appSpineName") (EVar "e")))
(DFunDef false "appSpineName" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "appSpineName") (EVar "f")))
(DFunDef false "appSpineName" ((PCon "EVar" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" ((PCon "ERef" (PVar "n") PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" ((PCon "EVarAt" (PVar "n") PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" ((PCon "EDictAt" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" (PWild) (EVar "None"))
(DTypeSig true "ordinalWord" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "ordinalWord" ((PLit (LInt 0))) (ELit (LString "first")))
(DFunDef false "ordinalWord" ((PLit (LInt 1))) (ELit (LString "second")))
(DFunDef false "ordinalWord" ((PLit (LInt 2))) (ELit (LString "third")))
(DFunDef false "ordinalWord" ((PLit (LInt 3))) (ELit (LString "fourth")))
(DFunDef false "ordinalWord" ((PLit (LInt 4))) (ELit (LString "fifth")))
(DFunDef false "ordinalWord" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "th"))))
(DTypeSig true "noImplFoundMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "noImplFoundMsg" ((PVar "iface") (PList (PVar "arg"))) (EIf (EApp (EVar "isUnboundTvar") (EVar "arg")) (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for any type"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "unqualified") (EVar "arg")))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "noImplFoundMsg" ((PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "plain") (EApp (EApp (EVar "map") (EVar "unqualified")) (EVar "args"))) (DoLet false true (PVar "distinct") (ELam ((PVar "ts")) (EApp (EVar "listLen") (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "ppMono")) (EVar "ts")))))) (DoLet false false (PVar "shown") (EIf (EBinOp "==" (EApp (EVar "distinct") (EVar "plain")) (EApp (EVar "distinct") (EVar "args"))) (EVar "plain") (EVar "args"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "shown")))) (ELit (LString ""))))))
(DTypeSig true "noImplAdvice" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "noImplAdvice" ((PVar "iface") (PVar "needed") (PVar "n") (PVar "applied") (PVar "homes")) (ELetGroup ((lgb "place" (clause () (EIf (EApp (EVar "isEmptyL") (EVar "homes")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " or "))) (EApp (EApp (EVar "map") (EVar "backticked")) (EVar "homes"))))) (ELit (LString "")))))) (lgb "written" (clause () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "write `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "implHeadText") (EVar "n")) (EVar "applied")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "")))))) (EIf (EApp (EVar "derivableIface") (EVar "iface")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add `deriving (")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ")` to `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` or "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString ""))) (EIf (EVar "otherwise") (EMatch (EVar "needed") (arm (PCon "Some" (PVar "line")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` and "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "written"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "otherIfaceNote" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "otherIfaceNote" ((PVar "other") (PVar "args") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "` implements `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`, a different interface that also declares `"))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "`"))))
(DTypeSig true "deferredTwinAdvice" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "deferredTwinAdvice" ((PVar "iface") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` implements `Deferred"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`, not `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "deferredSpelling") (EVar "iface")))) (ELit (LString ""))))
(DTypeSig false "deferredSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "deferredSpelling" ((PLit (LString "Thenable"))) (ELit (LString "write a `defer` block for `do`, and `deferThen` for `andThen`")))
(DFunDef false "deferredSpelling" ((PLit (LString "Applicative"))) (ELit (LString "write `deferPure` for `pure`, and `deferAp` for `ap`")))
(DFunDef false "deferredSpelling" (PWild) (ELit (LString "write `deferMap` for `map`")))
(DTypeSig true "noImplImportAdvice" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "noImplImportAdvice" ((PVar "iface") (PVar "n") (PVar "home")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "`, which declares `impl "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig true "appliedArgs" (TyFun (TyCon "Mono") (TyCon "Int")))
(DFunDef false "appliedArgs" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "a") PWild) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "appliedArgs") (EVar "a")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "appliedArgs") (EVar "a"))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "implHeadText" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "implHeadText" ((PVar "n") (PVar "applied")) (EIf (EBinOp "<=" (EVar "applied") (ELit (LInt 0))) (EVar "n") (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "take") (EVar "applied")) (EVar "missingArgNames"))))) (ELit (LString ")"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "derivableIface" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "derivableIface" ((PVar "iface")) (EApp (EApp (EVar "contains") (EVar "iface")) (EListLit (ELit (LString "Eq")) (ELit (LString "Ord")) (ELit (LString "Debug")) (ELit (LString "Display")) (ELit (LString "Generic")))))
(DTypeSig true "tupleImplArity" (TyCon "Int"))
(DFunDef false "tupleImplArity" () (ELit (LInt 5)))
(DTypeSig true "tupleImplIface" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "tupleImplIface" ((PVar "iface")) (EApp (EApp (EVar "contains") (EVar "iface")) (EListLit (ELit (LString "Eq")) (ELit (LString "Ord")) (ELit (LString "Debug")) (ELit (LString "Display")) (ELit (LString "Hashable")) (ELit (LString "Arbitrary")))))
(DTypeSig true "tupleImplLimitHint" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "tupleImplLimitHint" ((PVar "iface") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the prelude's `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` impls for tuples stop at "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "tupleImplArity")))) (ELit (LString " elements and this tuple has "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "; keep the values in a record with `deriving ("))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ")`, or nest a tuple"))))
(DTypeSig false "quotedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "quotedNames" ((PVar "names")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "n")) (ELit (LString "`"))))) (EVar "names"))))
(DTypeSig true "locKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "locKey" ((PCon "None")) (ELit (LString "")))
(DFunDef false "locKey" ((PCon "Some" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ""))))
(DTypeSig true "locWithin" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "locWithin" ((PCon "Loc" (PVar "outerFile") (PVar "l1") (PVar "c1") (PVar "l2") (PVar "c2")) (PCon "Loc" (PVar "file") (PVar "la") (PVar "ca") (PVar "lb") (PVar "cb"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EBinOp "<" (EVar "l1") (EVar "la")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "la")) (EBinOp "<=" (EVar "c1") (EVar "ca")))) (EBinOp "||" (EBinOp "<" (EVar "lb") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "lb") (EVar "l2")) (EBinOp "<=" (EVar "cb") (EVar "c2"))))) (EBinOp "==" (EVar "outerFile") (EVar "file"))))
(DTypeSig true "startKey" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "startKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EBinOp "+" (EBinOp "*" (EVar "line") (ELit (LInt 65536))) (EVar "col")))
(DTypeSig true "msgAtKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String"))))
(DFunDef false "msgAtKey" ((PVar "msg") (PVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\t@@\t"))) (EApp (EVar "$core.display") (EApp (EVar "locKey") (EVar "at")))) (ELit (LString ""))))
(DTypeSig true "writtenNames" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "writtenNames" ((PVar "text")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "text")) (arm (PList (PVar "only")) () (EVar "only")) (arm (PVar "parts") () (EApp (EVar "dropRenameSuffixes") (EVar "parts")))))
(DTypeSig false "dropRenameSuffixes" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "dropRenameSuffixes" ((PList)) (ELit (LString "")))
(DFunDef false "dropRenameSuffixes" ((PList (PVar "a"))) (EVar "a"))
(DFunDef false "dropRenameSuffixes" ((PCons (PVar "a") (PCons PWild (PCons PWild (PCons (PVar "n") (PCons (PVar "lb") (PVar "more"))))))) (EIf (EBinOp "&&" (EApp (EVar "allDigits") (EVar "n")) (EApp (EApp (EVar "startsWith") (ELit (LString "lb"))) (EVar "lb"))) (EBinOp "++" (EVar "a") (EApp (EVar "dropRenameSuffixes") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "lb"))) (EVar "lb")) (EVar "more")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "dropRenameSuffixes" ((PCons (PVar "a") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EApp (EVar "dropRenameSuffixes") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig true "writtenDiag" (TyFun (TyCon "TcDiag") (TyCon "TcDiag")))
(DFunDef false "writtenDiag" ((PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EApp (EVar "writtenNames") (EVar "msg"))) (EApp (EApp (EVar "map") (EVar "writtenNames")) (EVar "help"))) (EVar "fix")) (EVar "behind")))
(DTypeSig true "findTupleCand" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "findTupleCand" ((PVar "key") (PVar "cands")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "res") (PVar "help") (PVar "fix"))) (EIf (EBinOp "==" (EApp (EVar "ppMono") (EApp (EVar "normalize") (EVar "res"))) (EVar "key")) (EApp (EVar "Some") (ETuple (EVar "help") (EVar "fix"))) (EVar "None")))) (EVar "cands")))
(DTypeSig false "prependFinding" (TyFun (TyCon "DiagCode") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))))
(DFunDef false "prependFinding" (PWild PWild PWild (PCon "None") (PVar "ds")) (EVar "ds"))
(DFunDef false "prependFinding" ((PVar "code") (PVar "sev") (PVar "help") (PCon "Some" (PVar "found")) (PVar "ds")) (EBinOp "::" (EApp (EVar "writtenDiag") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EFieldAccess (EVar "found") "cfAt")) (EFieldAccess (EVar "found") "cfMessage")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))) (EVar "ds")))
(DTypeSig true "prependConflict" (TyFun (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))
(DFunDef false "prependConflict" () (EApp (EApp (EApp (EVar "prependFinding") (EVar "TConflictingImpl")) (ELit (LInt 1))) (EVar "None")))
(DTypeSig true "prependIncomparable" (TyFun (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))
(DFunDef false "prependIncomparable" () (EApp (EApp (EApp (EVar "prependFinding") (EVar "WIncomparableImpls")) (ELit (LInt 2))) (EApp (EVar "Some") (EVar "cohIncomparableHelp"))))
(DTypeSig true "isIncomparable" (TyFun (TyCon "TcDiag") (TyCon "Bool")))
(DFunDef false "isIncomparable" ((PVar "d")) (EBinOp "==" (EApp (EVar "tcCode") (EVar "d")) (EVar "WIncomparableImpls")))
(DTypeSig true "foundIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyApp (TyCon "Option") (TyCon "CohFinding")))))
(DFunDef false "foundIn" ((PVar "mid") (PCon "Some" (PVar "found"))) (EIf (EBinOp "==" (EFieldAccess (EVar "found") "cfModule") (EVar "mid")) (EApp (EVar "Some") (EVar "found")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "foundIn" (PWild PWild) (EVar "None"))
(DTypeSig true "dropAmbiguity" (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "dropAmbiguity" () (EApp (EVar "filterList") (ELam ((PVar "d")) (EBinOp "/=" (EApp (EVar "tcCode") (EVar "d")) (EVar "TAmbiguousInstance")))))
(DTypeSig true "topLevelEffectMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "topLevelEffectMsg" ((PVar "name") (PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "top-level value `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` performs "))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString " when it is initialised; a top-level value is initialised once at startup and must have an empty effect row. Make it a function, `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = ...`, and call `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ()` where it is read"))))
(DTypeSig true "openExportMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "openExportMsg" ((PVar "name") (PVar "shown") (PVar "owner")) (EBlock (DoLet false false (PVar "whose") (EIf (EBinOp "==" (EVar "owner") (EVar "name")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", which belongs to the value `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exported binding `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has the type `"))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "`, and nothing in this module determines the part shown as `_`"))) (EApp (EVar "$core.display") (EVar "whose"))) (ELit (LString "; an importing module cannot determine it"))))))
(DTypeSig true "openExportHelp" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "openExportHelp" ((PVar "owner") (PVar "shown") (PVar "isFunction")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "t")) (EBinOp "++" (EBinOp "++" (ELit (LString ", whose type here is `")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`,"))))) (EVar "shown"))) (DoLet false false (PVar "parameter") (EIf (EVar "isFunction") (EBinOp "++" (EBinOp "++" (ELit (LString ". If `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "` should work at every type, give it a parameter instead"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "give `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "typed"))) (ELit (LString " a type signature that says what stands at each `_`"))) (EApp (EVar "$core.display") (EVar "parameter"))) (ELit (LString ""))))))
(DTypeSig true "cyclicValueMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "cyclicValueMsg" ((PVar "name") (PVar "path") (PVar "others")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "top-level value `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` evaluates itself while it is initialised, through `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " -> "))) (EVar "path")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "alsoCyclic") (EVar "others")))) (ELit (LString "; a top-level value is initialised once, in dependency order, so it cannot depend on itself"))))
(DTypeSig false "alsoCyclic" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "alsoCyclic" ((PList)) (ELit (LString "")))
(DFunDef false "alsoCyclic" ((PList (PVar "other"))) (EBinOp "++" (EBinOp "++" (ELit (LString ", and so does `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`"))))
(DFunDef false "alsoCyclic" ((PVar "others")) (EBinOp "++" (EBinOp "++" (ELit (LString ", and so do ")) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "others")))) (ELit (LString ""))))
(DTypeSig false "parserHead" (TyCon "HeadKey"))
(DFunDef false "parserHead" () (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "parser")))) (ELit (LString "ParserE"))))
(DTypeSig true "cyclicValueHelp" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "cyclicValueHelp" ((PVar "name") (PVar "ty")) (EIf (EBinOp "==" (EApp (EApp (EVar "andThen") (EVar "ty")) (EVar "headTyconMono")) (EApp (EVar "Some") (EVar "parserHead"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a grammar that refers to itself is built with `recursive` of `parser`: write `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = recursive grammar`, and `grammar "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = ...` with the rules that refer to `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in its `where`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "make it a function, `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = ...`, or move the recursive reference under a `defer` block or a lambda that initialisation does not call"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "orphanImplMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "orphanImplMsg" ((PVar "iface") (PVar "head") (PVar "homes")) (EBlock (DoLet false false (PVar "named") (EIf (EApp (EVar "isEmptyL") (EVar "homes")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "homes")))) (ELit (LString ")"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl of `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` is an orphan: this module declares neither the interface nor a type in the head. Declare it in the module of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` or of one of the head's types"))) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ", or wrap the type in a local `data`"))))))
(DTypeSig true "helpText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "helpText" ((PLit (LString ""))) (EVar "None"))
(DFunDef false "helpText" ((PVar "help")) (EApp (EVar "Some") (EVar "help")))
(DTypeSig true "helpedKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "helpedKey" ((PVar "msg") (PCon "None")) (EVar "msg"))
(DFunDef false "helpedKey" ((PVar "msg") (PCon "Some" (PVar "help"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\t+help\t"))) (EApp (EVar "$core.display") (EVar "help"))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Kind" true) (mem "RecordInfo" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "DeclaringBinder" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "cohPpPair" false) (mem "dedupI" false) (mem "findTvName" false) (mem "monoUnboundIds" false) (mem "firstIdConflict" false) (mem "headIdConflict" false) (mem "HeadClash" true) (mem "headMonoNode" false) (mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "isPreludeOrigin" false) (mem "recordOwnerModule" false) (mem "recordResultMono" false) (mem "isUnboundTvar" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "MethodBodyKind" true))))
(DUse false (UseGroup ("types" "tc_impl_match") ((mem "CohFinding" true))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "labelIn" false) (mem "qualifyTypes" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isPreludeSpelling" false) (mem "authTermsSurface" false) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "Expr" true) (mem "isI64Head" false) (mem "KindAnn" true) (mem "kindAnnSource" false) (mem "Lit" true) (mem "Loc" true) (mem "patternMark" false) (mem "qualifierSource" false) (mem "TabKey" true) (mem "tabKeyName" false) (mem "Ty" true) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "DeadAlt" true))))
(DUse false (UseGroup ("types" "repr") ((mem "TypeNames" false) (mem "noTypeNames" false) (mem "typeNameOf" false) (mem "typeNamesOf" false) (mem "normalize" false) (mem "IfaceRef" true) (mem "Mono" true) (mem "ppAuthority" false) (mem "ppConName" false) (mem "ppEach" false) (mem "ppEffArgFmt" false) (mem "ppEffInsideTy" false) (mem "ppEffAtomTy" false) (mem "ppEffvarName" false) (mem "ppGo" false) (mem "ppMono" false) (mem "ppMonoIn" false) (mem "ppMonosShared" false) (mem "ppPredArgsShared" false) (mem "ppTy" false) (mem "ppTyAtom" false) (mem "tupleHeadTagTc" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" false) (mem "headKeyOfCon" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "findMap" false) (mem "last" false) (mem "take" false))))
(DUse false (UseGroup ("char") ((mem "isLowerAscii" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "trimLeft" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true) (mem "RowLeak" false) (mem "tcCode" false))))
(DUse false (UseGroup ("support" "foreign_names") ((mem "lowerTypeHelp" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "dedupBy" false) (mem "escStr" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false) (mem "setRefName" false) (mem "sortUniqS" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "atomsAsWritten" false) (mem "originPhrase" false) (mem "originPhraseIn" false) (mem "Atom" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomLabel" false) (mem "atomLabelOf" false) (mem "effLabelName" false) (mem "effLabelOrigin" false) (mem "Effvar" true) (mem "entriesText" false) (mem "renderAtoms" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authConsts" false) (mem "authIsTop" false) (mem "authNorm" false) (mem "authvarName" false) (mem "Authority" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "PathRefusal" true) (mem "drender" false) (mem "dsub" false) (mem "isStarPattern" false) (mem "isSubTop" false) (mem "pathRefusal" false) (mem "orderKey" false) (mem "retagParam" false))))
(DTypeSig true "effectInclusionMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "effectInclusionMsg" ((PVar "name") (PVar "escaping") (PList (PVar "required") (PVar "allowed"))) (EIf (EApp (EVar "isNonEmptyL") (EVar "escaping")) (EBlock (DoLet false false (PVar "labels") (EApp (EVar "renderAtoms") (EVar "escaping"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` performs <"))) (EApp (EVar "$core.display") (EVar "labels"))) (ELit (LString "> on a caller-chosen row "))) (EApp (EVar "$core.display") (EApp (EVar "rowText") (EVar "allowed")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declareRemedy") (EVar "labels")) (EVar "allowed")))) (ELit (LString ", or perform it through an argument"))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` runs the caller-chosen row "))) (EApp (EVar "$core.display") (EApp (EVar "rowText") (EVar "required")))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EApp (EVar "rowText") (EVar "allowed")))) (ELit (LString " is allowed; declare it on the arrow that runs it, `-> "))) (EApp (EVar "$core.display") (EApp (EVar "rowText") (EVar "required")))) (ELit (LString " ...`")))))
(DFunDef false "effectInclusionMsg" ((PVar "name") PWild (PVar "rows")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot prove effect row inclusion in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "rows")))) (ELit (LString ""))))
(DTypeSig true "storedFunctionHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "storedFunctionHelp" ((PVar "name")) (EMatch (EApp (EVar "sequencingIfaceOf") (EVar "name")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "iface")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a type that stores a function to run later takes the function's row as a parameter, as in `data Later (e : Effect) a = Later (Unit -> <e> a)`, and implements `Deferred")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` instead of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`"))))))
(DTypeSig false "sequencingIfaceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "sequencingIfaceOf" ((PLit (LString "map"))) (EApp (EVar "Some") (ELit (LString "Mappable"))))
(DFunDef false "sequencingIfaceOf" ((PLit (LString "ap"))) (EApp (EVar "Some") (ELit (LString "Applicative"))))
(DFunDef false "sequencingIfaceOf" ((PLit (LString "andThen"))) (EApp (EVar "Some") (ELit (LString "Thenable"))))
(DFunDef false "sequencingIfaceOf" (PWild) (EVar "None"))
(DTypeSig false "rowText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rowText" ((PVar "s")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "<"))) (EVar "s") (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ">")))))
(DTypeSig false "declareRemedy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "declareRemedy" ((PVar "labels") (PVar "allowed")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "allowed")) (ELit (LString "<"))) (EBinOp "++" (EBinOp "++" (ELit (LString "declare <")) (EApp (EVar "$core.display") (EVar "labels"))) (ELit (LString "> in that row"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "declare it, `<")) (EApp (EVar "$core.display") (EVar "labels"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "allowed"))) (ELit (LString ">`")))))
(DTypeSig true "patternIndexMsg" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "patternIndexMsg" ((PVar "term")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "term"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "a pattern-ranging `Authority L*` index is equated with ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ", which is not a pattern; write a pattern there, a text that ends in `*`"))))))
(DTypeSig true "renderFlatRow" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "String")))
(DFunDef false "renderFlatRow" ((PVar "f")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoExpr (EApp (EApp (EVar "ppEffArgFmt") (EApp (EVar "renderAtomsOrEmpty") (EApp (EVar "fst") (EVar "f")))) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "ppEffvarName") (EVar "ctx")) (EVar "m")))) (EApp (EVar "snd") (EVar "f"))))))))
(DTypeSig false "renderAtomsOrEmpty" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "renderAtomsOrEmpty" ((PList)) (ELit (LString "")))
(DFunDef false "renderAtomsOrEmpty" ((PVar "ls")) (EApp (EVar "renderAtoms") (EVar "ls")))
(DTypeSig true "joinMismatchMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinMismatchMsg" ((PVar "a") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect rows ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " cannot be made equal: each carries an effect variable the other has no room for; keep the method's effect variables distinct, or join them in the result index, `f (e | e2) b`"))))
(DTypeSig true "closedJoinMismatchMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "closedJoinMismatchMsg" ((PVar "open") (PVar "closed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect rows ")) (EApp (EVar "$core.display") (EVar "open"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "closed"))) (ELit (LString " cannot be made equal: "))) (EApp (EVar "$core.display") (EVar "closed"))) (ELit (LString " is closed, so it has no room for the effect variable of "))) (EApp (EVar "$core.display") (EVar "open"))) (ELit (LString "; write the open row in the type of the function that makes it, as a signature or, for a local function, as an annotation on its lambda, `f = ((x => ...) : A -> F "))) (EApp (EVar "$core.display") (EVar "open"))) (ELit (LString " B)`"))))
(DTypeSig true "pastRootHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pastRootHelp" ((PVar "advice")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString "; or widen the declared row to the label bare"))))
(DTypeSig true "unreadResultNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unreadResultNote" ((PVar "f") (PVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "what the local function `")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` returns is not read, so it keeps no bound; write it as a lambda where it is used, or as a top-level function that takes `"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "` and returns a `String @"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "`"))))
(DTypeSig true "selfCallNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "selfCallNote" ((PVar "f") (PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` is a local function that calls itself with another `"))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "`, and the calls a local function makes to itself share one; write `"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` as a top-level function with the same signature"))))
(DTypeSig true "rowLeakMsg" (TyFun (TyCon "RowLeak") (TyCon "String")))
(DFunDef false "rowLeakMsg" ((PVar "leak")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "performs <")) (EApp (EVar "$core.display") (EApp (EVar "entriesText") (EFieldAccess (EVar "leak") "rlPerformed")))) (ELit (LString "> where only <"))) (EApp (EVar "$core.display") (EApp (EVar "entriesText") (EFieldAccess (EVar "leak") "rlAllowed")))) (ELit (LString "> is allowed"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "leak") "rlWhy"))) (ELit (LString ""))))
(DTypeSig true "indexRowMismatchMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "indexRowMismatchMsg" ((PVar "here") (PVar "l1") (PVar "l2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect index mismatch: <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l1")))) (ELit (LString "> vs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l2")))) (ELit (LString ">; an effect row in a type argument is invariant, so write the same row on both sides or use a row variable, "))) (EApp (EVar "$core.display") (EApp (EVar "openRowHint") (EVar "l1")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "one"))) (EVar "l1")) (ELit (LString "other"))) (EVar "l2")))) (ELit (LString ""))))
(DTypeSig false "openRowHint" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "openRowHint" ((PList)) (ELit (LString "`e`")))
(DFunDef false "openRowHint" ((PVar "atoms")) (EBinOp "++" (EBinOp "++" (ELit (LString "`<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "atoms")))) (ELit (LString " | e>`"))))
(DTypeSig true "closedRowMismatchMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "closedRowMismatchMsg" ((PVar "here") (PVar "l1") (PVar "l2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect rows <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l1")))) (ELit (LString "> and <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l2")))) (ELit (LString "> cannot be made equal: the two values must have one type, and this position neither widens nor narrows a row; write the same row on both sides"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "one"))) (EVar "l1")) (ELit (LString "other"))) (EVar "l2")))) (ELit (LString ""))))
(DTypeSig true "patternDomainMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "patternDomainMsg" ((PVar "written") (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` ranges over patterns, but `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` is not a `Prefix` domain and has none; drop the `*`"))))
(DTypeSig true "qualifierShapeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifierShapeMsg" ((PVar "n") (PVar "shape")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` ranges over "))) (EApp (EVar "$core.display") (EVar "shape"))) (ELit (LString ""))))
(DTypeSig true "phantomExportMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String"))))))
(DFunDef false "phantomExportMsg" ((PVar "tyName") (PVar "ctor") (PVar "p") (PCon "True")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "constructor `")) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString "` of public type `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "` names its authority parameter `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` only inside a join, which carries none of its terms, so another module could invent an authority; export `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "` abstractly with `export data`, or give `"))) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString "` a field that carries `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` alone"))))
(DFunDef false "phantomExportMsg" ((PVar "tyName") (PVar "ctor") (PVar "p") (PCon "False")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "constructor `")) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString "` of public type `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "` carries its authority parameter `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` in no field, so another module could invent an authority; export `"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "` abstractly with `export data`, or give `"))) (EApp (EVar "$core.display") (EVar "ctor"))) (ELit (LString "` a field that carries `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "`"))))
(DTypeSig true "authorityParamAsRowMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "authorityParamAsRowMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` declares `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` as an authority, but a field uses it as an effect row; write a different variable for the row"))))
(DTypeSig true "authorityParamAsTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "authorityParamAsTypeMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` declares `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` as an authority, but a field uses it as a type; write a different variable for the type"))))
(DTypeSig true "ifaceParamAuthorityKindMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceParamAuthorityKindMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` declares `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` as an authority, but an interface parameter is a type or a graded constructor; index a data type with `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Authority L)` and implement the interface for it"))))
(DTypeSig true "unannotatedRowParamMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unannotatedRowParamMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is used as an effect row, but its head does not declare it one; declare the head as `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect) ...`"))))
(DTypeSig true "typeParamAsRowMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typeParamAsRowMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Type)` but is used as an effect row; declare it `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect)`"))))
(DTypeSig true "mixedVariableMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "mixedVariableMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is written both as an effect row and as a type; a variable has one kind, so give the row or the type another name"))))
(DTypeSig true "effectParamAsTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "effectParamAsTypeMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect)` but is used as an ordinary type; drop the annotation, or move `"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` into an effect position such as `Unit -> <"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "> a`"))))
(DTypeSig true "effectArrowOnDataHeadMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "KindAnn") (TyCon "String")))))
(DFunDef false "effectArrowOnDataHeadMsg" ((PVar "name") (PVar "p") (PVar "k")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared with kind `"))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString "`, but an arrow kind containing `Effect` is allowed on interface heads only; declare it `Effect` or an Effect-free kind"))))
(DTypeSig true "ifaceSlotDeclaredTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "KindAnn") (TyCon "String")))))
(DFunDef false "ifaceSlotDeclaredTypeMsg" ((PVar "name") (PVar "p") (PVar "k")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "kindAnnSource") (EVar "k")))) (ELit (LString ")`, but a method uses one of its `Type` slots as an effect row; declare that slot `Effect`"))))
(DTypeSig true "ifaceParamEffectKindMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceParamEffectKindMsg" ((PVar "name") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is declared `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect)`, but an interface parameter is a type constructor; write `("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : Effect -> Type -> Type)` for an effect-indexed constructor"))))
(DTypeSig true "unannotatedGradedParamMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))))
(DFunDef false "unannotatedGradedParamMsg" ((PVar "name") (PVar "p") (PVar "inferred")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type parameter `")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is used as an effect-indexed constructor, but its head does not declare it one; declare the head as `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "inferred")))) (ELit (LString ") ...`"))))
(DTypeSig true "requiresKindMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "requiresKindMsg" ((PVar "name") (PVar "sh")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "interface `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` requires `"))) (EApp (EVar "$core.display") (EVar "sh"))) (ELit (LString "` at a parameter whose kind differs from `"))) (EApp (EVar "$core.display") (EVar "sh"))) (ELit (LString "`'s own, and there is no coercion between `Type` and `Effect`; declare both heads at the same kind"))))
(DTypeSig true "argAtomsMsgFor" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))))
(DFunDef false "argAtomsMsgFor" ((PCon "Some" (PVar "iface")) (PVar "mname") (PVar "v") (PVar "esc")) (EApp (EApp (EApp (EApp (EVar "argAtomsUncoveredMsg") (EVar "iface")) (EVar "mname")) (EVar "v")) (EVar "esc")))
(DFunDef false "argAtomsMsgFor" ((PCon "None") (PVar "fname") (PVar "v") (PVar "esc")) (EApp (EApp (EApp (EVar "argAtomsUncoveredFnMsg") (EVar "fname")) (EVar "v")) (EVar "esc")))
(DTypeSig false "argAtomsUncoveredFnMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "argAtomsUncoveredFnMsg" ((PVar "fname") (PVar "v") (PVar "esc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect variable <")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> in function `"))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` carries <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "esc")))) (ELit (LString "> at an argument position, but a row carrying <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> does not include it; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "esc")))) (ELit (LString "> at every row where <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> appears"))))
(DTypeSig true "argOnlyEffVarMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "argOnlyEffVarMsg" ((PVar "iface") (PVar "mname") (PVar "v")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "argument-only effect variable <")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> in method `"))) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: it rides an argument but appears in none of the method's own effect rows; thread it through the method's row, `-> <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> ...`"))))
(DTypeSig false "argAtomsUncoveredMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))))
(DFunDef false "argAtomsUncoveredMsg" ((PVar "iface") (PVar "mname") (PVar "v") (PVar "esc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect variable <")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> in method `"))) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` carries <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "esc")))) (ELit (LString "> at an argument position, but a method row carrying <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> does not include it; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "esc")))) (ELit (LString "> at every row where <"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "> appears"))))
(DTypeSig false "renderEffTailVars" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "renderEffTailVars" ((PVar "vs")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ">"))))) (EVar "vs"))))
(DTypeSig true "authorityWholeLabelMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "authorityWholeLabelMsg" ((PVar "fn") (PVar "order")) (EBlock (DoLet false false (PVar "within") (EIf (EBinOp "==" (EVar "fn") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "in `")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "`, "))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: ")) (EApp (EVar "$core.display") (EVar "within"))) (ELit (LString "the authority of this value is a text one not known here, and a text says nothing where a "))) (EApp (EVar "$core.display") (EVar "order"))) (ELit (LString " is compared: the "))) (EApp (EVar "$core.display") (EVar "order"))) (ELit (LString " authority it gives is the whole label"))))))
(DTypeSig true "authorityWholeLabelCause" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))
(DFunDef false "authorityWholeLabelCause" ((PVar "fn") (PVar "order") (PVar "at")) (EBlock (DoLet false false (PVar "place") (EMatch (EVar "at") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " at line ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (DoLet false false (PVar "reads") (EIf (EBinOp "==" (EVar "fn") (ELit (LString ""))) (ELit (LString "a text authority not known where it is used is read")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "` reads a text authority not known where it is used"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "reads"))) (ELit (LString " as a whole "))) (EApp (EVar "$core.display") (EVar "order"))) (ELit (LString " label"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "; if this row comes from there, "))) (EApp (EVar "$core.display") (EApp (EVar "authorityWholeLabelHelp") (EVar "order")))) (ELit (LString ""))))))
(DTypeSig true "authorityWholeLabelHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "authorityWholeLabelHelp" ((PVar "order")) (EBlock (DoLet false false (PVar "example") (EIf (EBinOp "==" (EVar "order") (ELit (LString "program"))) (ELit (LString "git")) (ELit (LString "dir/*")))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "a bound is kept by annotating the value (`(v : String @\"")) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString "\")`), by writing it in place of the variable where a signature names the authority, or by indexing the value's type by the label it is used at"))))))
(DTypeSig true "authorityUnheldMsg" (TyFun (TyCon "String") (TyFun (TyCon "PathRefusal") (TyCon "String"))))
(DFunDef false "authorityUnheldMsg" ((PVar "fn") (PVar "why")) (EBlock (DoLet false false (PVar "within") (EIf (EBinOp "==" (EVar "fn") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "in `")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "`, "))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: ")) (EApp (EVar "$core.display") (EVar "within"))) (ELit (LString "no pattern holds this text where a path is compared, since "))) (EApp (EVar "$core.display") (EApp (EVar "textRefusalText") (EVar "why")))) (ELit (LString ": the authority it gives is the whole label"))))))
(DTypeSig true "authorityUnheldCause" (TyFun (TyCon "String") (TyFun (TyCon "PathRefusal") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))))
(DFunDef false "authorityUnheldCause" ((PVar "fn") (PVar "why") (PVar "at")) (EBlock (DoLet false false (PVar "place") (EMatch (EVar "at") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString " at line ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (DoLet false false (PVar "passes") (EIf (EBinOp "==" (EVar "fn") (ELit (LString ""))) (ELit (LString "a text is passed")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "` passes a text"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "passes"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " that no pattern holds where a path is compared, since "))) (EApp (EVar "$core.display") (EApp (EVar "textRefusalText") (EVar "why")))) (ELit (LString "; if this row comes from there, "))) (EApp (EVar "$core.display") (EApp (EVar "authorityUnheldHelp") (EVar "why")))) (ELit (LString ""))))))
(DTypeSig true "authorityUnheldHelp" (TyFun (TyCon "PathRefusal") (TyCon "String")))
(DFunDef false "authorityUnheldHelp" ((PCon "ClimbsOut")) (ELit (LString "write the text without the `..`")))
(DFunDef false "authorityUnheldHelp" ((PCon "FinalDots" (PVar "dots"))) (EIf (EBinOp "==" (EVar "dots") (ELit (LString ".."))) (ELit (LString "write the text without the `..`")) (ELit (LString "end the text with a `/`"))))
(DFunDef false "authorityUnheldHelp" ((PCon "NoSeparator")) (ELit (LString "begin what is appended to the directory with a `/`")))
(DTypeSig true "effectUndeterminedMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "effectUndeterminedMsg" ((PVar "iface") (PVar "mname") (PVar "vars")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "under-determined effect variable ")) (EApp (EVar "$core.display") (EApp (EVar "renderEffTailVars") (EVar "vars")))) (ELit (LString " in method `"))) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` of interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: it appears only in the return type, pinned by no argument; use a concrete row such as `<Stdout>`, or thread it through a callback `a -> <e> b`"))))
(DTypeSig true "kindName" (TyFun (TyCon "Kind") (TyCon "String")))
(DFunDef false "kindName" ((PCon "KType")) (ELit (LString "Type")))
(DFunDef false "kindName" ((PCon "KRow")) (ELit (LString "Effect")))
(DFunDef false "kindName" ((PCon "KAuth" (PVar "l") (PVar "pat"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Authority ")) (EApp (EVar "$core.display") (EApp (EVar "effLabelName") (EVar "l")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "patternMark") (EVar "pat")))) (ELit (LString ""))))
(DFunDef false "kindName" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "kindDomainName") (EVar "d")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "r")))) (ELit (LString ""))))
(DTypeSig false "kindDomainName" (TyFun (TyCon "Kind") (TyCon "String")))
(DFunDef false "kindDomainName" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EApp (EApp (EVar "KArrow") (EVar "d")) (EVar "r"))))) (ELit (LString ")"))))
(DFunDef false "kindDomainName" ((PVar "k")) (EApp (EVar "kindName") (EVar "k")))
(DTypeSig true "writtenKindArityMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "writtenKindArityMsg" ((PVar "written") (PVar "expected") (PVar "nArgs") (PVar "taken")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "written")))) (ELit (LString "` expects "))) (EApp (EVar "$core.display") (EApp (EVar "countTypeArguments") (EVar "expected")))) (ELit (LString ", got "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nArgs")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "writtenKindArityFix") (EApp (EVar "ppConName") (EVar "written"))) (EVar "expected")) (EVar "nArgs")) (EBinOp "::" (EVar "written") (EVar "taken"))))) (ELit (LString ""))))
(DTypeSig false "countTypeArguments" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "countTypeArguments" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " type "))) (EApp (EVar "$core.display") (EApp (EVar "argumentNoun") (EVar "n")))) (ELit (LString ""))))
(DTypeSig false "writtenKindArityFix" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "writtenKindArityFix" ((PVar "written") (PVar "expected") (PVar "nArgs") (PVar "taken")) (ELetGroup ((lgb "fresh" (clause () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "taken"))))) (EVar "missingArgNames"))))) (EIf (EBinOp ">" (EVar "nArgs") (EVar "expected")) (EBinOp "++" (EBinOp "++" (ELit (LString "remove the extra ")) (EApp (EVar "$core.display") (EApp (EVar "argumentNoun") (EBinOp "-" (EVar "nArgs") (EVar "expected"))))) (ELit (LString ""))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "nArgs") (ELit (LInt 0))) (EBinOp ">=" (EApp (EVar "listLen") (EVar "fresh")) (EVar "expected"))) (EApp (EApp (EVar "startsWith") (ELit (LString "("))) (EVar "written"))) (EBinOp "++" (EBinOp "++" (ELit (LString "write `(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "expected")) (EVar "fresh"))))) (ELit (LString ")`"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "nArgs") (ELit (LInt 0))) (EBinOp ">=" (EApp (EVar "listLen") (EVar "fresh")) (EVar "expected"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "write `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "take") (EVar "expected")) (EVar "fresh"))))) (ELit (LString "`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "supply the missing ")) (EApp (EVar "$core.display") (EApp (EVar "argumentNoun") (EBinOp "-" (EVar "expected") (EVar "nArgs"))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "missingArgNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "missingArgNames" () (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "g")) (ELit (LString "h")) (ELit (LString "k")) (ELit (LString "m")) (ELit (LString "n")) (ELit (LString "p"))))
(DTypeSig true "writtenKindMismatchMsg" (TyFun (TyCon "String") (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "String")))))
(DFunDef false "writtenKindMismatchMsg" ((PVar "written") (PVar "got") (PVar "want")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` has kind `"))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "got")))) (ELit (LString "`, but a type of kind `"))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "want")))) (ELit (LString "` is expected here; write a type of that kind"))))
(DTypeSig true "renderKindArrow" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))
(DFunDef false "renderKindArrow" ((PVar "ks")) (EApp (EApp (EVar "joinWith") (ELit (LString " -> "))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "kindDomainName")) (EVar "ks")) (EListLit (ELit (LString "Type"))))))
(DTypeSig true "implKindMismatchMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))))))
(DFunDef false "implKindMismatchMsg" ((PVar "iface") (PVar "ctor") (PVar "nApplied") (PVar "want") (PVar "got")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "instance head has the wrong kind for interface `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: its type parameter "))) (EApp (EVar "$core.display") (EApp (EVar "indexedKindClause") (EVar "want")))) (ELit (LString ", but "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "implHeadKindClause") (EVar "ctor")) (EVar "nApplied")) (EVar "got")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "implKindMismatchFix") (EVar "iface")) (EVar "ctor")) (EVar "nApplied")) (EVar "want")))) (ELit (LString ""))))
(DTypeSig false "indexedKindClause" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))
(DFunDef false "indexedKindClause" ((PVar "want")) (EIf (EApp (EVar "takesRow") (EVar "want")) (EBinOp "++" (EBinOp "++" (ELit (LString "is graded, kind `")) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "want")))) (ELit (LString "`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "has kind `")) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "want")))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "takesRow" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool")))
(DFunDef false "takesRow" ((PVar "want")) (ELetGroup ((lgb "isRow" (clause ((PCon "KRow")) (EVar "True")) (clause ((POr (PCon "KType") (PCon "KAuth" PWild PWild) (PCon "KArrow" PWild PWild))) (EVar "False")))) (EApp (EApp (EDictApp "any") (EVar "isRow")) (EVar "want"))))
(DTypeSig false "argumentNoun" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "argumentNoun" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "argument")) (ELit (LString "arguments"))))
(DTypeSig false "implHeadKindClause" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))))
(DFunDef false "implHeadKindClause" ((PVar "ctor") (PVar "nApplied") (PVar "got")) (EIf (EBinOp "<=" (EVar "nApplied") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "` has kind `"))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "got")))) (ELit (LString "`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this head applies ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nApplied")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "argumentNoun") (EVar "nApplied")))) (ELit (LString " to `"))) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "`, leaving kind `"))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "got")))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "implKindMismatchFix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String"))))))
(DFunDef false "implKindMismatchFix" ((PVar "iface") (PVar "ctor") (PVar "nApplied") (PVar "want")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "nApplied") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "takesRow") (EVar "want")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "an instance covers every index, so write `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "` with no arguments"))) (EIf (EApp (EVar "not") (EApp (EVar "takesRow") (EVar "want"))) (ELit (LString "use a type whose parameters have the interface's kinds as the head")) (EIf (EBinOp ">" (EVar "nApplied") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a graded interface binds the whole row-indexed family, so write `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "` with no arguments"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "give `")) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EVar "ctor")))) (ELit (LString "` a parameter used in an effect position at each `Row` slot, such as a field `Unit -> <e> a`, or implement a non-graded interface for it"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "implTupleHeadKindMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "String")))))
(DFunDef false "implTupleHeadKindMsg" ((PVar "iface") (PVar "n") (PVar "want")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "instance head `")) (EApp (EVar "$core.display") (EApp (EVar "ppConName") (EApp (EVar "tupleHeadTagTc") (EVar "n"))))) (ELit (LString "` has the wrong kind for interface `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: its type parameter "))) (EApp (EVar "$core.display") (EApp (EVar "indexedKindClause") (EVar "want")))) (ELit (LString ", but a tuple is kind `Type`; "))) (EApp (EVar "$core.display") (EIf (EApp (EVar "takesRow") (EVar "want")) (ELit (LString "implement a non-graded interface for it, or use a row-indexed data type as the head")) (ELit (LString "use a type whose parameters have the interface's kinds as the head"))))) (ELit (LString ""))))
(DTypeSig true "boundOffTextMsg" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "String"))))
(DFunDef false "boundOffTextMsg" ((PVar "ty") (PVar "ps")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the bound `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ps")))) (ELit (LString "` is written on `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "`, and only a `String` lies within a bound"))))
(DTypeSig true "boundOffTextHelp" (TyFun (TyApp (TyCon "Option") (TyCon "Ty")) (TyCon "String")))
(DFunDef false "boundOffTextHelp" ((PCon "Some" (PVar "moved"))) (EBinOp "++" (EBinOp "++" (ELit (LString "write the bound on the text, as `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "moved")))) (ELit (LString "`"))))
(DFunDef false "boundOffTextHelp" ((PCon "None")) (ELit (LString "write the bound on a `String`, or drop it")))
(DTypeSig true "binderDomainTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "binderDomainTypeMsg" ((PVar "n") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "named argument `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has type `"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "` but is written with a domain, and only a `String` argument has an authority; give `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` the type `String` or drop the domain"))))
(DTypeSig true "binderTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "binderTypeMsg" ((PVar "n") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "named argument `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has type `"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "`, but an effect atom names it as an authority, and only a `String` argument can be one; give `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` the type `String` or write the label bare"))))
(DTypeSig true "binderDomainMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binderDomainMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "authority `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used at labels from different domains, and one authority has one domain; name a second binder for the other label"))))
(DTypeSig true "binderOrderMsg" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "binderOrderMsg" ((PVar "n") (PTuple (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "authority `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used at a label that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "a")))) (ELit (LString " and at one that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "b")))) (ELit (LString ", and one pattern admits different strings in each; name a second binder for the other label"))))
(DTypeSig false "orderWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "orderWord" ((PLit (LString "path"))) (ELit (LString "paths")))
(DFunDef false "orderWord" ((PLit (LString "program"))) (ELit (LString "program names")))
(DFunDef false "orderWord" ((PLit (LString "axes"))) (ELit (LString "axis by axis")))
(DFunDef false "orderWord" (PWild) (ELit (LString "text")))
(DTypeSig true "stickyDiagsInPushOrder" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag")))))
(DFunDef false "stickyDiagsInPushOrder" ((PVar "diags")) (EApp (EApp (EVar "dedupBy") (EVar "tcDiagGoalKey")) (EApp (EVar "reverseL") (EVar "diags"))))
(DTypeSig true "tcDiagGoalKey" (TyFun (TyTuple (TyCon "String") (TyCon "TcDiag")) (TyCon "String")))
(DFunDef false "tcDiagGoalKey" ((PTuple (PVar "mid") (PCon "TcDiag" (PVar "code") PWild (PVar "loc") (PVar "msg") PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "locGoalKey") (EVar "loc")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))
(DTypeSig true "authorityIndexMsg" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "authorityIndexMsg" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "sa") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "a"))) (DoLet false false (PVar "sb") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "b"))) (DoLet false false (PTuple (PVar "x") (PVar "y")) (EIf (EBinOp "<=" (EVar "sa") (EVar "sb")) (ETuple (EVar "sa") (EVar "sb")) (ETuple (EVar "sb") (EVar "sa")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "authority index mismatch: ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString "; an authority in a type argument is invariant, so write the same index on both sides, or one variable in place of both"))))))
(DTypeSig true "authorityOrderMsg" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))))
(DFunDef false "authorityOrderMsg" ((PVar "a") (PVar "b") (PTuple (PVar "oa") (PVar "ob"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "said") (EMatch (ETuple (EApp (EApp (EApp (EVar "writtenAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "a")) (EApp (EApp (EApp (EVar "writtenAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "sa")) (PCon "Some" PWild)) ((GBool (EApp (EApp (EVar "sameBinderName") (EVar "a")) (EVar "b")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " is used at a label that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString " and at one that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString "")))) (arm (PTuple (PCon "Some" (PVar "sa")) (PCon "Some" (PVar "sb"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString "")))) (arm (PTuple (PCon "Some" (PVar "sa")) (PCon "None")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString " and what it meets here compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString "")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "sb"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString " and what it meets here compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString "")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "an authority that compares ")) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "oa")))) (ELit (LString " meets one that compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EVar "ob")))) (ELit (LString " here")))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "authority index mismatch: ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "; one pattern admits different strings in each, so the two are different authorities however they are spelt"))))))
(DTypeSig false "writtenAuthority" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writtenAuthority" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AVar" (PVar "cell")) ((GBool (EApp (EVar "isNone") (EApp (EVar "authvarName") (EVar "cell"))))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "q"))))))
(DTypeSig false "sameBinderName" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "sameBinderName" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authNorm") (EVar "a")) (EApp (EVar "authNorm") (EVar "b"))) (arm (PTuple (PCon "AVar" (PVar "x")) (PCon "AVar" (PVar "y"))) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "authvarName") (EVar "x"))) (EBinOp "==" (EApp (EVar "authvarName") (EVar "x")) (EApp (EVar "authvarName") (EVar "y"))))) (arm PWild () (EVar "False"))))
(DTypeSig true "authorityCoverMsg" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "String"))))
(DFunDef false "authorityCoverMsg" ((PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "lower"))) (DoLet false false (PVar "hi") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "upper"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "authority index mismatch: ")) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " is not covered by "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; stay within "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ", or widen the row's authority for the label"))))))
(DTypeSig true "authorityTermTextIn" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "authorityTermTextIn" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EIf (EApp (EVar "authIsTop") (EVar "q")) (ELit (LString "the whole domain")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))))
(DTypeSig true "residualFailureMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "residualFailureMsg" ((PVar "callee") (PVar "lo") (PVar "hi") (PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "callee"))) (ELit (LString "` needs "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " to lie within "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " here, but this use does not satisfy it; pass values whose authorities do"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))
(DTypeSig true "residualOrderMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "String")))))))
(DFunDef false "residualOrderMsg" ((PVar "callee") (PVar "hi") (PVar "label") (PVar "upper") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "callee"))) (ELit (LString "` needs "))) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))) (ELit (LString ", which compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "p"))))) (ELit (LString ", to lie within "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ", which compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "upper"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "orderRemedy") (EVar "label")) (EVar "upper")))) (ELit (LString ""))))
(DTypeSig true "starSpelling" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "starSpelling" ((PVar "n") (PCon "Some" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` pattern-ranging, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String @"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*)` or `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*)`"))))
(DFunDef false "starSpelling" ((PVar "n") (PCon "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` pattern-ranging, `@L*` or `Authority L*`"))))
(DTypeSig true "paramVarianceMismatchMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "paramVarianceMismatchMsg" ((PVar "here") (PVar "l1") (PVar "l2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect row mismatch inside a non-covariant type argument: <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l1")))) (ELit (LString "> vs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "l2")))) (ELit (LString ">; the two rows must be equal here, so write the same row on both sides, or eta-expand a freshly built function, `(s => f s)`"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "one"))) (EVar "l1")) (ELit (LString "other"))) (EVar "l2")))) (ELit (LString ""))))
(DTypeSig true "instanceRowsDifferMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "instanceRowsDifferMsg" ((PVar "iface") (PVar "heads") (PVar "goals")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "heads")))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "goals")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` is the instance for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`, and an instance holds only at the effect rows its head writes; the two differ in a row, so give this use the head's own type (an annotation fixes a row that is inferred) or declare the instance at this row"))))))
(DTypeSig true "instanceHeadDiffersMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "instanceHeadDiffersMsg" ((PVar "iface") (PVar "heads") (PVar "goals")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "heads")))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "goals")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` is the instance for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`, and it matches this use only with an effect row or an authority left out: where the head writes one type, the use has types that differ in one. An instance converts neither, so give those positions one type"))))))
(DTypeSig true "instanceQualifiersDifferMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "instanceQualifiersDifferMsg" ((PVar "iface") (PVar "heads") (PVar "goals")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "head") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "heads")))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "goals")))) (DoLet false false (PVar "remedy") (EMatch (EVar "heads") (arm (PList (PVar "one")) () (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EListLit (EVar "one"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "annotate the value at `")) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString "` to forget its authority, as in `(e : "))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString ")`, or the container holding it at its type, as in `(xs : List "))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ")`")))))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "use it at `")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "`, where an annotation forgets its authority")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` is the instance for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`, and an instance of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` holds only at the type its head writes, which carries no authority: through `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` it can hand on a value bounded by nothing, so "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ", or declare the instance over a type variable where the qualifier sits so the qualifier travels with it"))))))
(DTypeSig true "constraintElsewhereHelp" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "constraintElsewhereHelp" ((PVar "iface") (PVar "stated") (PVar "goals")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "held") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "stated")))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "goals")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the constraints in scope give `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString "`, which does not answer `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`: the two differ in an effect row or an authority, and a constraint answers a goal only at its own; state the constraint at the goal's type"))))))
(DTypeSig true "elselessIfHelp" (TyCon "String"))
(DFunDef false "elselessIfHelp" () (ELit (LString "an `if` without `else` has type Unit, so add an `else` branch or make the `then` branch Unit")))
(DTypeSig true "appendsNumber" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "appendsNumber" ((PVar "a") (PVar "b")) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "a")) (EApp (EVar "isNumber") (EVar "b"))) (EBinOp "&&" (EApp (EVar "isNumber") (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "b")))))
(DTypeSig false "isNumber" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isNumber" ((PVar "t")) (EBinOp "||" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Int"))) (EVar "t")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Float"))) (EVar "t"))))
(DTypeSig true "interpolateHelp" (TyCon "String"))
(DFunDef false "interpolateHelp" () (ELit (LString "`++` joins two strings; to put a number in one, interpolate it, as in `\"total: \\{n}\"`")))
(DTypeSig true "constrainedApplicationText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "constrainedApplicationText" ((PVar "app") (PVar "plain") (PVar "ifaces")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "`"))))) (EVar "ifaces")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "app"))) (ELit (LString "` is a value whose type implements "))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ", and `"))) (EApp (EVar "$core.display") (EVar "plain"))) (ELit (LString "` is not"))))))
(DTypeSig true "unitTwinText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unitTwinText" ((PVar "callee")) (EIf (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "forEach"))) (EVar "callee")) (EApp (EVar "Some") (ELit (LString "`forEach` takes a function that returns a `Thenable`, such as an `Option` or an `Async`; for one that returns `Unit`, write `each`"))) (EVar "None")))
(DTypeSig true "sameSpellingHint" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "sameSpellingHint" ((PVar "here") (PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "map") (EApp (EVar "idConflictHelp") (EVar "here"))) (EApp (EApp (EVar "sameSpelledTypes") (EVar "a")) (EVar "b"))))
(DTypeSig false "sameSpelledTypes" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "HeadClash")))))
(DFunDef false "sameSpelledTypes" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b"))) (EApp (EApp (EVar "headIdConflict") (EVar "a")) (EVar "b")) (EIf (EVar "otherwise") (EApp (EApp (EVar "firstIdConflict") (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "typeMismatchMsg" (TyFun (TyCon "TypeScope") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "typeMismatchMsg" ((PVar "scope") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "mismatchSides") (EVar "scope")) (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: ")) (EApp (EVar "$core.display") (EVar "left"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "right"))) (ELit (LString ""))))))
(DTypeSig true "exportedIntHelp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "exportedIntHelp" ((PVar "n") (PVar "mid")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "optionOr") (EVar "mid")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "mid"))))) (DoLet false false (PVar "bare") (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "n"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an `Int` in `"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "`, as a whole number declared with no type is; write `"))) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString " : Float` there, or `intToFloat "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` here"))))))
(DTypeSig true "swappedArgumentsHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "swappedArgumentsHelp" ((PVar "callee") (PVar "functionFirst")) (EBlock (DoLet false false (PVar "order") (EIf (EVar "functionFirst") (ELit (LString "the function before the value")) (ELit (LString "the value before the function")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString "this call"))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "callee")))) (ELit (LString " takes "))) (EApp (EVar "$core.display") (EVar "order"))) (ELit (LString ": these two arguments are in each other's place"))))))
(DTypeSig true "performingLocalHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "performingLocalHelp" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` keeps one type for all its uses, because its right-hand side performs effects and is evaluated once; a function, `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " () = ...`, is evaluated at each call `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " ()` and may have another type at each"))))
(DTypeSig true "mismatchSides" (TyFun (TyCon "TypeScope") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "mismatchSides" ((PVar "scope") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "plain") (EApp (EApp (EApp (EVar "renderedSides") (EVar "scope")) (EApp (EVar "unqualified") (EVar "a"))) (EApp (EVar "unqualified") (EVar "b")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "plain")) (EApp (EVar "snd") (EVar "plain"))) (EApp (EApp (EApp (EVar "renderedSides") (EVar "scope")) (EVar "a")) (EVar "b")) (EVar "plain")))))
(DTypeSig false "renderedSides" (TyFun (TyCon "TypeScope") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "renderedSides" ((PVar "scope") (PVar "a") (PVar "b")) (EMatch (EApp (EApp (EVar "qualifyTypes") (EVar "scope")) (EListLit (EVar "a") (EVar "b"))) (arm (PList (PVar "left") (PVar "right")) () (ETuple (EApp (EApp (EVar "ppMonoIn") (EApp (EVar "labelIn") (EVar "scope"))) (EVar "left")) (EApp (EApp (EVar "ppMonoIn") (EApp (EVar "labelIn") (EVar "scope"))) (EVar "right")))) (arm PWild () (ETuple (EApp (EVar "ppMono") (EVar "a")) (EApp (EVar "ppMono") (EVar "b"))))))
(DTypeSig true "unqualified" (TyFun (TyCon "Mono") (TyCon "Mono")))
(DFunDef false "unqualified" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "TApp") (EApp (EVar "unqualified") (EVar "f"))) (EApp (EVar "unqualified") (EVar "x")))) (arm (PCon "TFun" (PVar "d") (PVar "row") (PVar "r")) () (EApp (EApp (EApp (EVar "TFun") (EApp (EVar "unqualified") (EVar "d"))) (EVar "row")) (EApp (EVar "unqualified") (EVar "r")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "unqualified") (EVar "inner"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "t"))))
(DTypeSig false "optionOfOtherHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "optionOfOtherHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EApp (EApp (EVar "isOptionOf") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "isOptionOf") (EVar "b")) (EVar "a"))) (EApp (EVar "Some") (ELit (LString "one side is an `Option` of the other, a value that may be absent; match on `Some` and `None`, or give a default with `optionOr`"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isOptionOf" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isOptionOf" ((PVar "opt") (PVar "plain")) (EMatch (EApp (EVar "normalize") (EVar "opt")) (arm (PCon "TApp" (PVar "h") (PVar "x")) () (EBinOp "&&" (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Option"))) (EVar "h")) (EBinOp "==" (EApp (EVar "ppMono") (EVar "x")) (EApp (EVar "ppMono") (EVar "plain"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "arrayListHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "arrayListHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Array"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Array"))) (EVar "b")))) (EApp (EVar "Some") (ELit (LString "one side is an `Array` and the other a `List`: `[|1, 2|]` is an array and `[1, 2]` a list; `array.fromList` makes an array of a list, and `toList` a list of an array"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "builtinHeadIs" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "builtinHeadIs" ((PVar "name") (PVar "t")) (EBinOp "==" (EApp (EVar "headTyconMono") (EVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EVar "OriginBuiltin")) (EVar "name")))))
(DTypeSig true "shapeMismatchHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "shapeMismatchHint" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "findMap") (ELam ((PVar "hint")) (EApp (EApp (EVar "hint") (EVar "a")) (EVar "b")))) (EListLit (EVar "optionOfOtherHint") (EVar "optionResultHint") (EVar "stringContainerHint") (EVar "arrayListHint") (EVar "intFloatHint") (EVar "charHint") (EVar "refHint"))))
(DTypeSig false "stringCharsHelp" (TyCon "String"))
(DFunDef false "stringCharsHelp" () (ELit (LString "a `String` is not a container: `string.chars` gives the list of its characters, and `string.fromChars` makes a string of such a list")))
(DTypeSig false "stringContainerHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stringContainerHint" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "holdsChars" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" PWild (PVar "x")) () (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Char"))) (EVar "x")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isNone") (EApp (EVar "headTyconMono") (EVar "t"))) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "t"))) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Array"))) (EVar "t"))))) (arm PWild () (EVar "False")))))) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "a")) (EApp (EVar "holdsChars") (EVar "b"))) (EBinOp "&&" (EApp (EVar "holdsChars") (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "b")))) (EApp (EVar "Some") (EVar "stringCharsHelp")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "optionResultHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "optionResultHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Option"))) (EVar "a")) (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Result"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Result"))) (EVar "a")) (EApp (EApp (EVar "preludeHeadIs") (ELit (LString "Option"))) (EVar "b")))) (EApp (EVar "Some") (ELit (LString "one side is an `Option`, `Some x` or `None`, and the other a `Result`, `Ok x` or `Err e`; `okOr e` makes a `Result` of an `Option`, and `toOption` an `Option` of a `Result`"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "preludeHeadIs" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "preludeHeadIs" ((PVar "name") (PVar "t")) (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "isPreludeOrUnstamped") (EVar "o")))) (arm PWild () (EVar "False"))))
(DTypeSig false "intFloatHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "intFloatHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Int"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Float"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Float"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Int"))) (EVar "b")))) (EApp (EVar "Some") (ELit (LString "an `Int` is not converted to a `Float` by itself; write `intToFloat n`, or `floatToInt x` to drop a fraction"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "charHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "charHint" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Char"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "a")) (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Char"))) (EVar "b")))) (EApp (EVar "Some") (ELit (LString "`'a'` is a `Char` and `\"a\"` a `String`; `charToStr c` makes a string of a character"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "refHint" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "isRef" (clause ((PVar "t")) (EBinOp "==" (EApp (EVar "headTyconMono") (EVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "headKeyOfCon") (EVar "OriginBuiltin")) (ELit (LString "Ref")))))))) (EIf (EBinOp "&&" (EBinOp "/=" (EApp (EVar "isRef") (EVar "a")) (EApp (EVar "isRef") (EVar "b"))) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isUnboundTvar") (EVar "a")) (EApp (EVar "isUnboundTvar") (EVar "b"))))) (EApp (EVar "Some") (ELit (LString "a `Ref` is a cell: `Ref 0` makes one and `!r` reads it, so only a name bound to a `Ref` can be written"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "functionValueHint" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "functionValueHint" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "valueSide" (clause ((PVar "d") (PVar "other")) (EIf (EApp (EVar "isUnboundTvar") (EVar "other")) (EVar "None") (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Unit"))) (EVar "d")) (EApp (EVar "Some") (ELit (LString "one side is a function that was not called; give it its argument, `()`"))) (EIf (EVar "otherwise") (EApp (EVar "Some") (ELit (LString "one side is a function: a call is missing an argument or has two in the other order, or a definition and its signature take different numbers of parameters"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a")) (EApp (EVar "normalize") (EVar "b"))) (arm (PTuple (PCon "TFun" PWild PWild PWild) (PCon "TFun" PWild PWild PWild)) () (EVar "None")) (arm (PTuple (PCon "TFun" (PVar "d") PWild PWild) (PVar "other")) () (EApp (EApp (EVar "valueSide") (EVar "d")) (EVar "other"))) (arm (PTuple (PVar "other") (PCon "TFun" (PVar "d") PWild PWild)) () (EApp (EApp (EVar "valueSide") (EVar "d")) (EVar "other"))) (arm PWild () (EVar "None")))))
(DTypeSig true "shapeOfGoalHint" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "shapeOfGoalHint" ((PLit (LString "Num")) (PVar "arg")) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "String"))) (EVar "arg")) (EApp (EVar "Some") (ELit (LString "`+` adds numbers; join strings with `++`, and put a number in one as `\"total: \\{n}\"`"))) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "arg")) (EApp (EVar "Some") (ELit (LString "`+` adds numbers; join lists with `++`"))) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Unit"))) (EVar "arg")) (EApp (EVar "Some") (EVar "argumentInParens")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "shapeOfGoalHint" ((PLit (LString "Semigroup")) (PVar "arg")) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "Unit"))) (EVar "arg")) (EApp (EVar "Some") (EVar "argumentInParens")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "shapeOfGoalHint" (PWild (PVar "arg")) (EMatch (EApp (EVar "normalize") (EVar "arg")) (arm (PCon "TFun" PWild PWild PWild) () (EApp (EVar "Some") (ELit (LString "this value is a function, so a call is probably missing an argument")))) (arm PWild () (EVar "None"))))
(DTypeSig true "listElementHint" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "listElementHint" ((PVar "target")) (EIf (EApp (EApp (EVar "builtinHeadIs") (ELit (LString "List"))) (EVar "target")) (EApp (EVar "Some") (ELit (LString "a `List` has no element to set; `updateAt i x xs` of `list` makes the changed list, and `array.fromList` an `Array`"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "argumentInParens" (TyCon "String"))
(DFunDef false "argumentInParens" () (ELit (LString "a call takes its argument before an operator does; write `println (a ++ b)`")))
(DTypeSig true "noMethodsHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "noMethodsHelp" ((PVar "fname")) (EBinOp "++" (EBinOp "++" (ELit (LString "a value has no methods; a function comes before its arguments, as in `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString " x`"))))
(DTypeSig false "lowerTypeNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lowerTypeNote" ((PVar "names")) (EMatch (EApp (EApp (EVar "findMap") (EVar "lowerTypeHelp")) (EVar "names")) (arm (PCon "Some" (PVar "help")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "help"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "isPreludeOrUnstamped" (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))
(DFunDef false "isPreludeOrUnstamped" ((PCon "OriginModule" (PVar "m"))) (EBinOp "==" (EVar "m") (ELit (LString "core"))))
(DFunDef false "isPreludeOrUnstamped" (PWild) (EVar "True"))
(DTypeSig false "idConflictHelp" (TyFun (TyCon "String") (TyFun (TyCon "HeadClash") (TyCon "String"))))
(DFunDef false "idConflictHelp" ((PVar "here") (PRec "HeadClash" ((rf "name" None) (rf "left" None) (rf "right" None)) false)) (EBlock (DoLet false true (PVar "phrase") (ELam ((PVar "origin")) (EMatch (EVar "origin") (arm (PCon "OriginModule" (PVar "m")) ((GBool (EBinOp "==" (EVar "m") (EVar "here")))) (ELit (LString "this module"))) (arm PWild () (EApp (EVar "originPhrase") (EVar "origin")))))) (DoLet false false (PVar "remedy") (EIf (EBinOp "||" (EApp (EVar "isPreludeOrigin") (EVar "left")) (EApp (EVar "isPreludeOrigin") (EVar "right"))) (ELit (LString "build this value with a constructor or function of the type this position expects")) (ELit (LString "import the one you mean instead of declaring a second type with that name")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "two different types share the name `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`: one comes from "))) (EApp (EVar "$core.display") (EApp (EVar "phrase") (EVar "left")))) (ELit (LString ", the other from "))) (EApp (EVar "$core.display") (EApp (EVar "phrase") (EVar "right")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))
(DTypeSig true "sharedLabelClause" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))))
(DFunDef false "sharedLabelClause" ((PVar "here") (PVar "one") (PVar "xs") (PVar "other") (PVar "ys")) (EMatch (EApp (EApp (EVar "sharedLabel") (EVar "xs")) (EVar "ys")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "y"))) () (EBlock (DoLet false false (PVar "lead") (EIf (EBinOp "==" (EVar "one") (ELit (LString "one"))) (EVar "one") (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; two different effects share the name `")) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "x")))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString " comes from "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "labelOriginPhrase") (EVar "here")) (EVar "x")))) (ELit (LString ", the "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "labelOriginPhrase") (EVar "here")) (EVar "y")))) (ELit (LString ""))))))))
(DTypeSig false "sharedLabel" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyTuple (TyCon "Atom") (TyCon "Atom"))))))
(DFunDef false "sharedLabel" ((PVar "xs") (PVar "ys")) (EApp (EApp (EVar "findMap") (ELam ((PVar "x")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "y")) (ETuple (EVar "x") (EVar "y")))) (EApp (EApp (EDictApp "find") (EApp (EVar "sharesLabelSpelling") (EVar "x"))) (EVar "ys"))))) (EVar "xs")))
(DTypeSig true "pathRefusalClause" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))
(DFunDef false "pathRefusalClause" ((PVar "xs") (PVar "ys")) (EBlock (DoLet false false (PVar "refusalIn") (ELam ((PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "y")) (EBinOp "==" (EApp (EVar "atomKey") (EVar "x")) (EApp (EVar "atomKey") (EVar "y"))))) (EVar "ys"))) (ELam ((PVar "y")) (EApp (EApp (EVar "authorityPathRefusal") (EApp (EVar "atomAuth") (EVar "x"))) (EApp (EVar "atomAuth") (EVar "y"))))))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (EVar "refusalIn")) (EVar "xs")) (arm (PCon "Some" (PVar "why")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EApp (EVar "pathRefusalText") (EVar "why")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig true "authorityPathRefusal" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "PathRefusal")))))
(DFunDef false "authorityPathRefusal" ((PVar "lower") (PVar "upper")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "authConsts") (EVar "lower"))) (ELam ((PVar "los")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "authConsts") (EVar "upper"))) (ELam ((PVar "his")) (ELet false (PVar "outside") (EApp (EApp (EVar "filterList") (ELam ((PVar "lo")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "dsub") (EVar "lo"))) (EVar "his"))))) (EVar "los")) (EApp (EApp (EVar "findMap") (ELam ((PVar "lo")) (EApp (EApp (EVar "findMap") (EApp (EVar "pathRefusal") (EVar "lo"))) (EVar "his")))) (EVar "outside"))))))))
(DTypeSig true "orderRefusal" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Param")))))
(DFunDef false "orderRefusal" ((PVar "lower") (PVar "upper")) (EMatch (ETuple (EApp (EVar "authConsts") (EVar "lower")) (EApp (EVar "authConsts") (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "los")) (PCon "Some" (PAs "his" (PCons PWild PWild)))) () (EBlock (DoLet false false (PVar "foreign") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EApp (EVar "orderKey") (EVar "p")) (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isSubTop") (EVar "p")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "h")) (EBinOp "==" (EApp (EVar "orderKey") (EVar "h")) (EApp (EVar "orderKey") (EVar "p"))))) (EVar "his")))))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "p")) (EIf (EApp (EVar "foreign") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EVar "None")))) (EVar "los"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "namePatternRefusal" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyCon "Param")))))
(DFunDef false "namePatternRefusal" ((PVar "lower") (PVar "upper")) (EMatch (ETuple (EApp (EVar "authConsts") (EVar "lower")) (EApp (EVar "authConsts") (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "los")) (PCon "Some" (PCons (PAs "bound" (PCon "PProgram" (PCon "Some" PWild))) PWild))) () (EApp (EApp (EVar "findMap") (ELam ((PVar "p")) (EMatch (EVar "p") (arm (PCon "PPrefix" (PCon "Some" PWild)) ((GBool (EApp (EVar "isSubTop") (EApp (EApp (EVar "retagParam") (EVar "bound")) (EVar "p"))))) (EApp (EVar "Some") (EVar "p"))) (arm PWild () (EVar "None"))))) (EVar "los"))) (arm PWild () (EVar "None"))))
(DTypeSig true "refusalSubject" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "refusalSubject" ((PLit (LString ""))) (ELit (LString "the value here")))
(DFunDef false "refusalSubject" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig true "namePatternRefusalMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyCon "String")))))
(DFunDef false "namePatternRefusalMsg" ((PVar "name") (PVar "hi") (PVar "p")) (EBlock (DoLet false false (PVar "lo") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches the text "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ", which holds paths as well as program names, where its declared bound "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " holds program names alone; bound the value by `@Exec "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString "`, or widen the declared bound to the label bare"))))))
(DTypeSig true "orderRefusalMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "String")))))))
(DFunDef false "orderRefusalMsg" ((PVar "name") (PVar "hi") (PVar "label") (PVar "upper") (PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "p"))))) (ELit (LString ", which compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "p"))))) (ELit (LString ", where its declared bound "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "upper"))))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "orderRemedy") (EVar "label")) (EVar "upper")))) (ELit (LString ""))))
(DTypeSig false "orderRemedy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Param") (TyCon "String"))))
(DFunDef false "orderRemedy" ((PVar "label") (PVar "upper")) (EBlock (DoLet false false (PVar "remedy") (EMatch (EVar "label") (arm (PCon "Some" (PVar "l")) ((GBool (EBinOp "==" (EApp (EVar "orderKey") (EVar "upper")) (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "so name the label in the bound, as in `@")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "trimLeft") (EApp (EVar "drender") (EVar "upper"))))) (ELit (LString "`")))) (arm PWild () (ELit (LString "so a value of one is not within the other"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "one pattern admits different strings in each, ")) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))
(DTypeSig true "qualifierLabelOrderMsg" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "String")))))
(DFunDef false "qualifierLabelOrderMsg" ((PVar "l") (PVar "own") (PVar "top")) (EIf (EBinOp "==" (EApp (EVar "orderKey") (EVar "own")) (EApp (EVar "orderKey") (EVar "top"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` and the qualifier's other terms are of different domains; a qualifier's terms are of one label's domain"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` compares "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "own"))))) (ELit (LString " and the qualifier's other terms compare "))) (EApp (EVar "$core.display") (EApp (EVar "orderWord") (EApp (EVar "orderKey") (EVar "top"))))) (ELit (LString "; a qualifier's terms are of one label's domain"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "pathRefusalText" (TyFun (TyCon "PathRefusal") (TyCon "String")))
(DFunDef false "pathRefusalText" ((PCon "ClimbsOut")) (ELit (LString "a `..` after a named directory is not resolved, because the directory can be a symlink")))
(DFunDef false "pathRefusalText" ((PCon "FinalDots" (PVar "dots"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the path's last component `")) (EApp (EVar "$core.display") (EVar "dots"))) (ELit (LString "` names a directory, not a file whose name begins with `"))) (EApp (EVar "$core.display") (EVar "dots"))) (ELit (LString "`"))))
(DFunDef false "pathRefusalText" ((PCon "NoSeparator")) (ELit (LString "a path with no `/` after the directory's name may be a sibling of the directory, and a `/` is read only where the append writes it")))
(DTypeSig false "textRefusalText" (TyFun (TyCon "PathRefusal") (TyCon "String")))
(DFunDef false "textRefusalText" ((PCon "ClimbsOut")) (ELit (LString "a `..` there may lead anywhere")))
(DFunDef false "textRefusalText" ((PCon "FinalDots" (PVar "dots"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a last component `")) (EApp (EVar "$core.display") (EVar "dots"))) (ELit (LString "` there is no name that begins with `"))) (EApp (EVar "$core.display") (EVar "dots"))) (ELit (LString "`"))))
(DFunDef false "textRefusalText" ((PCon "NoSeparator")) (EApp (EVar "pathRefusalText") (EVar "NoSeparator")))
(DTypeSig true "textBoundRefusalText" (TyFun (TyCon "PathRefusal") (TyCon "String")))
(DFunDef false "textBoundRefusalText" ((PVar "why")) (EBinOp "++" (EBinOp "++" (ELit (LString "the bound compares text, but a value it holds may be used where a path is taken, and ")) (EApp (EVar "$core.display") (EApp (EVar "textRefusalText") (EVar "why")))) (ELit (LString ""))))
(DTypeSig true "plainPartMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "plainPartMsg" ((PVar "name") (PVar "hi")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " has a part read as a plain `String` where the type here bounds it by "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; what is stored in place has one type, so write the bounded type on the value given for the part, as in `(value : T)` for a part of type `T`"))))
(DTypeSig true "starBoundMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "starBoundMsg" ((PVar "name") (PVar "hi") (PVar "isIndex")) (EBlock (DoLet false false (PTuple (PVar "place") (PVar "remedy")) (EIf (EVar "isIndex") (ETuple (ELit (LString "the value's type has the index")) (ELit (LString "write the index for the whole domain, `*` with no quotes"))) (ETuple (ELit (LString "its declared bound is")) (ELit (LString "leave the bound out, since a plain `String` is a value of any authority"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches the whole domain where "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ", which holds every text but the empty one; "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))))))
(DTypeSig false "sharesLabelSpelling" (TyFun (TyCon "Atom") (TyFun (TyCon "Atom") (TyCon "Bool"))))
(DFunDef false "sharesLabelSpelling" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "atomLabel") (EVar "a")) (EApp (EVar "atomLabel") (EVar "b"))) (EBinOp "/=" (EApp (EVar "atomKey") (EVar "a")) (EApp (EVar "atomKey") (EVar "b")))))
(DTypeSig false "labelOriginPhrase" (TyFun (TyCon "String") (TyFun (TyCon "Atom") (TyCon "String"))))
(DFunDef false "labelOriginPhrase" ((PVar "here")) (EBinOp ">>" (EBinOp ">>" (EVar "atomLabelOf") (EVar "effLabelOrigin")) (EApp (EVar "originPhraseIn") (EVar "here"))))
(DTypeSig true "doRequiresMonadMsg" (TyCon "String"))
(DFunDef false "doRequiresMonadMsg" () (ELit (LString "`do` needs a value whose type implements `Thenable`, such as `Option` or `Result`; for IO sequencing use a bare indented block instead of `do`")))
(DTypeSig true "deferRequiresMonadMsg" (TyCon "String"))
(DFunDef false "deferRequiresMonadMsg" () (ELit (LString "`defer` needs a value whose type implements `DeferredThenable`, such as `Async`; for `Option`, `Result` or `List` use `do` instead")))
(DTypeSig true "bindOutsideDoMsg" (TyCon "String"))
(DFunDef false "bindOutsideDoMsg" () (ELit (LString "`<-` is only valid inside a `do` block; outside one, bind the value with `let x = ...`")))
(DTypeSig true "qualifierBinderTypeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifierBinderTypeMsg" ((PVar "n") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "named argument `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` has type `"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "`, but a qualifier names it as an authority, and only a `String` argument has one; qualify by a `String` argument or drop `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` from the qualifier"))))
(DTypeSig true "binderNoDomainMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "binderNoDomainMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the qualifier names `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`, but no binder domain, effect atom or index in this signature gives it a domain; write one on the binder, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String @FileRead)`, or name the label it bounds, `<FileRead "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ">`"))))
(DTypeSig true "fieldBinderMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fieldBinderMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used as an authority, but an argument of a field's type binds none; give the type an `Authority` parameter, such as `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Authority FileRead)`, and write the argument as `String @"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig true "nestedBinderMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nestedBinderMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used as an authority, but only a signature's own arguments bind one, not those of a function type inside it; bind `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` on the signature, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String) ->`, and write the inner argument as `String @"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig true "joinDomainMsg" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinDomainMsg" ((PVar "ns")) (EBinOp "++" (EBinOp "++" (ELit (LString "the joined qualifier ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EApp (EApp (EMethodRef "map") (EVar "EPName")) (EVar "ns"))))) (ELit (LString " joins authorities from different domains; qualify by authorities of one label's domain"))))
(DTypeSig true "nameNotAuthorityMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nameNotAuthorityMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is used as an authority, but nothing binds it as one; bind it as a named argument, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String) ->`, or an `Authority`-kinded index"))))
(DTypeSig true "rowKindMismatchMsg" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "rowKindMismatchMsg" ((PVar "labels") (PVar "tail")) (EBinOp "++" (EBinOp "++" (ELit (LString "the row <")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "labels")) (EVar "tail")))) (ELit (LString "> is written at a type-argument position that is not row-kinded; write an ordinary type here"))))
(DData Public "ShownRow" () ((variant "ShownRow" (ConPos (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig false "broughtBy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "broughtBy" () (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "alias")) (EBinOp "++" (EBinOp "++" (ELit (LString ", which the alias `")) (EApp (EVar "$core.display") (EVar "alias"))) (ELit (LString "` brings,"))))))
(DTypeSig true "rowUnderRowMsg" (TyFun (TyCon "ShownRow") (TyFun (TyCon "ShownRow") (TyCon "String"))))
(DFunDef false "rowUnderRowMsg" ((PCon "ShownRow" (PVar "outer") (PVar "outerTail") (PVar "outerAlias")) (PCon "ShownRow" (PVar "under") (PVar "underTail") (PVar "underAlias"))) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "map") (EVar "ppEffAtomTy")) (EVar "outer"))) (DoLet false false (PVar "more") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "atom")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "ppEffAtomTy") (EVar "atom"))) (EVar "written"))))) (EVar "under"))) (DoLet false false (PVar "tails") (EBinOp "++" (EVar "outerTail") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EVar "outerTail"))))) (EVar "underTail")))) (DoLet false false (PVar "above") (EIf (EBinOp "==" (EVar "outerAlias") (EVar "underAlias")) (EVar "None") (EVar "outerAlias"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the row <")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "under")) (EVar "underTail")))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EVar "broughtBy") (EVar "underAlias")))) (ELit (LString " is written under the row <"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "outer")) (EVar "outerTail")))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EVar "broughtBy") (EVar "above")))) (ELit (LString ", and a result carries one row; write the atoms in one row, <"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EBinOp "++" (EVar "outer") (EVar "more"))) (EVar "tails")))) (ELit (LString ">"))))))
(DTypeSig true "headRowMsg" (TyFun (TyCon "String") (TyFun (TyCon "ShownRow") (TyCon "String"))))
(DFunDef false "headRowMsg" ((PVar "place") (PCon "ShownRow" (PVar "labels") (PVar "tail") (PVar "alias"))) (EBlock (DoLet false false (PVar "row") (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "labels")) (EVar "tail")))) (ELit (LString ">")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the row ")) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "broughtBy") (EVar "alias")))) (ELit (LString " leads "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ", where no arrow carries it: an instance is chosen by the type under the row, and a method performs what its interface's signature says; write the type without the row"))))))
(DTypeSig true "strayRowMsg" (TyFun (TyCon "ShownRow") (TyCon "String")))
(DFunDef false "strayRowMsg" ((PCon "ShownRow" (PVar "labels") (PVar "tail") (PVar "alias"))) (EBlock (DoLet false false (PVar "row") (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "labels")) (EVar "tail")))) (ELit (LString ">")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the row ")) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "broughtBy") (EVar "alias")))) (ELit (LString " is on no arrow here, so nothing would carry it; write it before the result of the arrow that performs it, as in `A -> "))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString " B`"))))))
(DTypeSig true "aliasArityMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "aliasArityMsg" ((PVar "n") (PVar "expected") (PVar "got")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type alias `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` takes "))) (EApp (EVar "$core.display") (EApp (EVar "argumentCount") (EVar "expected")))) (ELit (LString " but is applied to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "got")))) (ELit (LString ""))))
(DTypeSig false "argumentCount" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "argumentCount" ((PLit (LInt 1))) (ELit (LString "1 argument")))
(DFunDef false "argumentCount" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " arguments"))))
(DTypeSig true "ordinaryInPatternSlotMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ordinaryInPatternSlotMsg" ((PVar "n") (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` ranges over every authority of `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`, but it fills an `Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*` slot, which takes only patterns; declare `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` pattern-ranging, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : String @"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*)` or `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*)`"))))
(DTypeSig true "exactInPatternSlotMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "exactInPatternSlotMsg" ((PVar "l") (PVar "written") (PVar "closed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is an exact element of `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`, but it fills an `Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "*` slot, which takes only patterns; write the least pattern that holds it, `"))) (EApp (EVar "$core.display") (EVar "closed"))) (ELit (LString "`, or `*`"))))
(DTypeSig true "authorityAsTypeMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "authorityAsTypeMsg" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is an authority binder but is used here as a type; write a different name for the type variable"))))
(DTypeSig true "authorityTermAsTypeMsg" (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyCon "String")))
(DFunDef false "authorityTermAsTypeMsg" ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the authority term `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "p")))) (ELit (LString "` is written where a type goes; it belongs in an `Authority`-kinded type argument such as `Handle "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "p")))) (ELit (LString "`"))))
(DTypeSig true "typeVarAsAuthorityMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typeVarAsAuthorityMsg" ((PVar "n") (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` is a type variable, but this slot is `Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`; declare a parameter of the type as one in its head, `("))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ")`, or write an authority here: a binder's name, or a term such as `\"pattern/*\"` or `*`"))))
(DTypeSig true "typeAsAuthorityMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typeAsAuthorityMsg" ((PVar "ty") (PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "` is a type, but this slot is `Authority "))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`; write an authority here: a binder's name, a literal of the label's domain, or `*`"))))
(DTypeSig true "typeInRowSlotMsg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "typeInRowSlotMsg" ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "the type `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "` is written at a row-kinded type-argument position; write an effect row here, such as `<>`, `<Stdout>` or `<IO | e>`"))))
(DTypeSig true "existentialScopeMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "existentialScopeMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "this pattern opens the existential authority `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EVar "name")))) (ELit (LString "`, which only a `match` arm or a function clause can scope; match on the value, or take it as a clause parameter"))))
(DTypeSig true "orTooManyMsg" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "orTooManyMsg" ((PVar "n") (PVar "cap")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the or-patterns here expand to ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " alternatives, over the limit of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cap")))) (ELit (LString "; split the pattern into nested matches"))))
(DTypeSig true "discardedValueMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "discardedValueMsg" ((PVar "desc")) (EBinOp "++" (EBinOp "++" (ELit (LString "this statement's value (")) (EApp (EVar "$core.display") (EVar "desc"))) (ELit (LString ") is discarded; only a `Unit` expression may stand alone as a statement"))))
(DTypeSig true "discardedValueFix" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))
(DFunDef false "discardedValueFix" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") PWild PWild))) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "sl")) (EVar "sc")) (ELit (LString "let _ = ")))))
(DFunDef false "discardedValueFix" ((PCon "None")) (EVar "None"))
(DTypeSig true "fieldNotInAllCtorsMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "fieldNotInAllCtorsMsg" ((PVar "fname") (PVar "tname") (PVar "sib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` is not declared by every constructor of `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "sib"))) (ELit (LString "` has no `"))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`; match on the constructor instead of using `."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))))
(DTypeSig true "fieldPositionDiffersMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "String"))))))
(DFunDef false "fieldPositionDiffersMsg" ((PVar "fname") (PVar "tname") (PTuple (PVar "a") (PVar "i")) (PTuple (PVar "b") (PVar "j"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` is at different positions in the constructors of `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "`: it is field "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString " of `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` but field "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "j") (ELit (LInt 1)))))) (ELit (LString " of `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`; match on the constructor instead of using `."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))))
(DTypeSig true "fieldTypeDiffersMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "String"))))))))
(DFunDef false "fieldTypeDiffersMsg" ((PVar "fname") (PVar "tname") (PVar "a") (PVar "ta") (PVar "b") (PVar "tb")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "sa") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "ta"))) (DoLet false false (PVar "sb") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "tb"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` has different types in the constructors of `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "`: it is `"))) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "` but `"))) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "`; match on the constructor instead of using `."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))))))
(DTypeSig true "updateMultiCtorMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "updateMultiCtorMsg" ((PVar "fn") (PVar "tname") (PVar "rname") (PVar "others") (PVar "ctors")) (EBlock (DoLet false false (PVar "pat") (EIf (EApp (EVar "isEmptyL") (EVar "others")) (ELit (LString "...")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "others")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString " = ..."))) (EVar "others")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot update field `")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "` on `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "`, which has more than one constructor ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "ctors"))))) (ELit (LString "); match on the constructor and rebuild the value in its arm, as in `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EVar "pat"))) (ELit (LString " } => "))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EVar "rebuilt"))) (ELit (LString " }`"))))))
(DTypeSig true "variantUpdateBaseMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "variantUpdateBaseMsg" ((PVar "base") (PVar "cname") (PVar "tname") (PVar "ctors")) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "ctors")))) (DoExpr (EMatch (EVar "base") (arm (PCon "Some" (PVar "x")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot update `")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "` has more than one constructor ("))) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString "), and `"))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is not bound by a pattern of `"))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot update this value as `")) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "` has more than one constructor ("))) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString "), and only a name bound by a pattern of `"))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "` is known to hold one"))))))))
(DTypeSig true "variantUpdateBaseHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))))
(DFunDef false "variantUpdateBaseHelp" ((PVar "base") (PVar "cname") (PVar "field")) (ELetGroup ((lgb "bindable" (clause ((PCons (PVar "first") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "isLowerAscii") (EVar "first")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (ELit (LChar "."))) (EVar "rest"))))) (clause ((PList)) (EVar "False")))) (EBlock (DoLet false false (PVar "x") (EMatch (EVar "base") (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "bindable") (EApp (EVar "S.chars") (EVar "name"))))) (EVar "name")) (arm PWild () (ELit (LString "v"))))) (DoLet false false (PVar "assigned") (EMatch (EVar "field") (arm (PCon "Some" (PVar "f")) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " = ...")))) (arm (PCon "None") () (ELit (LString "..."))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "match on it and update the name the arm binds, as in `")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "@("))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString " { ... }) => "))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "assigned"))) (ELit (LString " }`")))))))
(DTypeSig true "variantUpdateOtherCtorMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "variantUpdateOtherCtorMsg" ((PVar "x") (PVar "cname") (PVar "other") (PVar "declaring")) (EBlock (DoLet false false (PVar "which") (EIf (EBinOp "==" (EVar "other") (EVar "cname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "` that module `"))) (EApp (EVar "$core.display") (EVar "declaring"))) (ELit (LString "` declares"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot update `")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` as `"))) (EApp (EVar "$core.display") (EVar "cname"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "` is bound by a pattern of "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ""))))))
(DTypeSig true "ambiguousFieldDeclsMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))) (TyCon "String"))))))
(DFunDef false "ambiguousFieldDeclsMsg" ((PVar "own") (PVar "fname") (PVar "owners") (PVar "cands")) (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "cands"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "listLen") (EApp (EVar "dedup") (EVar "keys"))) (EApp (EVar "listLen") (EVar "keys"))) (EApp (EApp (EApp (EVar "ambiguousFieldExampleMsg") (EVar "fname")) (EVar "owners")) (EApp (EApp (EApp (EVar "ownedKeyOr") (EApp (EVar "headL") (EVar "owners"))) (EVar "own")) (EVar "cands"))) (EBlock (DoLet false false (PVar "tys") (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "fieldDeclTypeName")) (EVar "cands")))) (DoLet false false (PVar "descrs") (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "fieldDeclDescr")) (EVar "cands")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous field `.")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`: it is declared by "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and by "))) (EVar "descrs")))) (ELit (LString " and the record type is undetermined; annotate the record, as in `(r : "))) (EApp (EVar "$core.display") (EApp (EVar "headL") (EVar "tys")))) (ELit (LString ")."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`")))))))))
(DTypeSig false "ownedKeyOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RecordInfo"))) (TyCon "String")))))
(DFunDef false "ownedKeyOr" ((PVar "fallback") (PVar "own") (PVar "cands")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "ri"))) (EBinOp "==" (EApp (EVar "recordOwnerModule") (EVar "ri")) (EApp (EVar "Some") (EVar "own"))))) (EVar "cands")) (arm (PCons (PTuple (PVar "k") PWild) PWild) () (EVar "k")) (arm (PList) () (EVar "fallback"))))
(DTypeSig false "fieldDeclTypeName" (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "String")))
(DFunDef false "fieldDeclTypeName" ((PTuple (PVar "k") (PVar "ri"))) (EApp (EApp (EVar "optionOr") (EVar "k")) (EApp (EVar "headTyconNameMono") (EApp (EVar "recordResultMono") (EVar "ri")))))
(DTypeSig false "fieldDeclDescr" (TyFun (TyTuple (TyCon "String") (TyCon "RecordInfo")) (TyCon "String")))
(DFunDef false "fieldDeclDescr" ((PTuple (PVar "k") (PVar "ri"))) (EMatch (EApp (EVar "recordOwnerModule") (EVar "ri")) (arm (PCon "Some" (PVar "mid")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "fieldDeclTypeName") (ETuple (EVar "k") (EVar "ri"))))) (ELit (LString "` from module `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "fieldDeclTypeName") (ETuple (EVar "k") (EVar "ri"))))) (ELit (LString "`"))))))
(DTypeSig false "headL" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "headL" ((PList)) (ELit (LString "")))
(DFunDef false "headL" ((PCons (PVar "x") PWild)) (EVar "x"))
(DTypeSig true "fieldFixFrom" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))
(DFunDef false "fieldFixFrom" ((PCon "Some" (PCon "Loc" (PVar "f") PWild PWild (PVar "el") (PVar "ec"))) (PVar "written") (PVar "sug")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "el")) (EBinOp "+" (EVar "ec") (ELit (LInt 1)))) (EVar "el")) (EBinOp "+" (EBinOp "+" (EVar "ec") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "written")))) (EVar "sug"))))
(DFunDef false "fieldFixFrom" ((PCon "None") PWild PWild) (EVar "None"))
(DTypeSig true "unknownFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unknownFieldMsg" ((PVar "fname") (PVar "rname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "`"))))
(DTypeSig true "undeclaredFieldMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "undeclaredFieldMsg" ((PVar "fname") (PVar "receiver")) (EBlock (DoLet false false (PVar "whose") (EMatch (EVar "receiver") (arm (PCon "Some" (PVar "ty")) () (EBinOp "++" (EBinOp "++" (ELit (LString " in `")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "`")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "whose"))) (ELit (LString ": no record type in scope declares a field of that name"))))))
(DTypeSig true "fieldOfFunctionMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fieldOfFunctionMsg" ((PVar "fname") (PVar "receiver")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "receiver"))) (ELit (LString "`: a function has no fields; to compose functions write `f << g` or `g >> f`, and to use a name a module exports, import it (`import m.{"))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "}`) or qualify it through an alias (`import m as M`, then `M."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`)"))))
(DTypeSig true "abstractFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "abstractFieldMsg" ((PVar "tname") (PVar "fname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "tname"))) (ELit (LString "` is exported abstractly, so its field `"))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` is not accessible; declare it `public export` to expose its fields"))))
(DTypeSig true "patternArityMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "patternArityMsg" ((PVar "name") (PVar "takes") (PVar "got")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "constructor `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes "))) (EApp (EVar "$core.display") (EApp (EVar "argumentCount") (EVar "takes")))) (ELit (LString " but this pattern gives it "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "got")))) (ELit (LString ""))))
(DTypeSig true "repeatedFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repeatedFieldMsg" ((PVar "fname") (PVar "rname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "` is given a value twice; keep one of them"))))
(DTypeSig true "repeatedPatFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repeatedPatFieldMsg" ((PVar "fname") (PVar "rname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "` is matched twice; keep one of them"))))
(DTypeSig true "missingFieldMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "missingFieldMsg" ((PVar "fname") (PVar "rname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "missing field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "`"))))
(DTypeSig false "ambiguousFieldExampleMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ambiguousFieldExampleMsg" ((PVar "fname") (PVar "owners") (PVar "example")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous field `.")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`: it is declared by "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "owners"))))) (ELit (LString " and the record type is undetermined; annotate the record, as in `(r : "))) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString ")."))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "`"))))
(DTypeSig true "unknownRecordMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unknownRecordMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown record type `")) (EVar "name")) (ELit (LString "`"))))
(DTypeSig true "unknownCtorMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unknownCtorMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown constructor `")) (EVar "name")) (ELit (LString "`"))))
(DTypeSig true "unboundVarMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unboundVarMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable `")) (EVar "name")) (ELit (LString "`"))))
(DTypeSig true "u64RangeText" (TyCon "String"))
(DFunDef false "u64RangeText" () (ELit (LString "0..18446744073709551615")))
(DTypeSig true "i64RangeText" (TyCon "String"))
(DFunDef false "i64RangeText" () (ELit (LString "-9223372036854775808..9223372036854775807")))
(DTypeSig true "wideAnnotateHelp" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "wideAnnotateHelp" ((PVar "shown") (PVar "negated")) (EBlock (DoLet false false (PVar "ty") (EIf (EVar "negated") (ELit (LString "I64")) (ELit (LString "U64")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "only a `U64` or an `I64` holds a literal above 2^62; annotate it as `(")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ")`"))))))
(DTypeSig true "bangOnBoolMsg" (TyCon "String"))
(DFunDef false "bangOnBoolMsg" () (ELit (LString "`!` dereferences a `Ref` and does not negate a `Bool`; use `not x`")))
(DTypeSig true "bangOnBoolHelp" (TyCon "String"))
(DFunDef false "bangOnBoolHelp" () (ELit (LString "use `not x`; `!x` reads a `Ref` cell, so it needs a `Ref a`, not a `Bool`")))
(DTypeSig true "contraRowMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))))
(DFunDef false "contraRowMsg" ((PVar "here") (PVar "le") (PVar "la") (PVar "extras")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a function whose parameter admits only <")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "la")))) (ELit (LString "> is used where one admitting <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "le")))) (ELit (LString "> is expected, so a caller could pass an argument performing <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "extras")))) (ELit (LString ">; declare that parameter with <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "le")))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "performed one"))) (EVar "extras")) (ELit (LString "admitted one"))) (EVar "la")))) (ELit (LString ""))))
(DTypeSig true "lambdaWhereValueMsg" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "lambdaWhereValueMsg" ((PVar "names") (PVar "count") (PVar "tyName")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: this lambda takes ")) (EApp (EVar "$core.display") (EApp (EVar "parameterCount") (EDictApp "count")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "namedParameters") (EVar "names")))) (ELit (LString ", but the type expected here is "))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString ", which is not a function"))))
(DTypeSig false "parameterCount" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "parameterCount" ((PLit (LInt 1))) (ELit (LString "1 parameter")))
(DFunDef false "parameterCount" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " parameters"))))
(DTypeSig false "namedParameters" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))
(DFunDef false "namedParameters" ((PCon "Some" (PVar "names"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "names"))))) (ELit (LString ")"))))
(DFunDef false "namedParameters" ((PCon "None")) (ELit (LString "")))
(DTypeSig true "lambdaCallMeantHelp" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "lambdaCallMeantHelp" ((PVar "f") (PVar "params")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` is a function in scope, and here it is the lambda's first parameter; to call `"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` with a lambda, put the lambda in parentheses: `"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "params")))) (ELit (LString " => ...)`"))))
(DTypeSig true "notAFunctionMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "notAFunctionMsg" ((PVar "tyName")) (EApp (EApp (EVar "notAFunctionMsgFor") (EVar "None")) (EVar "tyName")))
(DTypeSig true "notAFunctionMsgFor" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notAFunctionMsgFor" ((PCon "Some" (PVar "name")) (PVar "tyName")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has type "))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString " and is not a function; it cannot be applied to an argument"))))
(DFunDef false "notAFunctionMsgFor" ((PCon "None") (PVar "tyName")) (EBinOp "++" (EBinOp "++" (ELit (LString "this expression has type ")) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString " and is not a function; it cannot be applied to an argument"))))
(DTypeSig true "wordOperatorHint" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "wordOperatorHint" ((PLit (LString "and"))) (EApp (EVar "Some") (ELit (LString "`and` is not an operator; write `a && b`"))))
(DFunDef false "wordOperatorHint" ((PLit (LString "or"))) (EApp (EVar "Some") (ELit (LString "`or` is not an operator; write `a || b`"))))
(DFunDef false "wordOperatorHint" (PWild) (EVar "None"))
(DTypeSig true "notAFunctionHint" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "notAFunctionHint" ((PCon "Some" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a value, not a function; remove the argument"))))
(DFunDef false "notAFunctionHint" ((PCon "None")) (ELit (LString "this is a value, not a function; remove the argument")))
(DTypeSig true "overAppliedMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "overAppliedMsg" ((PVar "name") (PVar "takes") (PVar "applied")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes "))) (EApp (EVar "$core.display") (EApp (EVar "argumentCount") (EVar "takes")))) (ELit (LString " but is applied to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "applied")))) (ELit (LString ""))))
(DTypeSig true "joinedStatementText" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "joinedStatementText" ((PVar "name") (PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " is read as one more argument, since inside brackets a new line begins no statement; end a line with the `=>` of the lambda and indent its body below, or move the statements to a function of their own"))))
(DTypeSig true "calleeSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "calleeSpelling" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "setRefName")) (ELit (LString "setRef")) (EVar "n")))
(DTypeSig false "calleeLabel" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "calleeLabel" ((PCon "Some" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "calleeLabel" ((PCon "None")) (ELit (LString "this function")))
(DTypeSig true "containerArgMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "containerArgMsg" ((PVar "fn") (PVar "argTy")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "calleeLabel") (EVar "fn")))) (ELit (LString " expects a container such as `List` here but got `"))) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DTypeSig true "containerArgHint" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "containerArgHint" ((PCon "Some" (PLit (LString "length"))) (PLit (LString "String"))) (ELit (LString "a string's length is the `string` module's own `length`: write `import string as S`, then `S.length`")))
(DFunDef false "containerArgHint" ((PCon "Some" (PLit (LString "isEmpty"))) (PLit (LString "String"))) (ELit (LString "a string is empty when it equals `\"\"`, so compare it: `s == \"\"`")))
(DFunDef false "containerArgHint" (PWild (PLit (LString "String"))) (EVar "stringCharsHelp"))
(DFunDef false "containerArgHint" (PWild (PLit (LString "Bytes"))) (ELit (LString "convert the `Bytes` to an `Array` of its bytes with `bytes.toArray` first")))
(DFunDef false "containerArgHint" (PWild (PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "convert the `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "` to a `List` first"))))
(DTypeSig true "doBindArgMsg" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "doBindArgMsg" ((PCon "True") (PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "this `defer` block needs a `DeferredThenable` value here, such as `Async`, but got `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DFunDef false "doBindArgMsg" ((PCon "False") (PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "this `do` block needs a `Thenable` value here, such as `Option` or `Result`, but got `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DTypeSig true "doBindArgHint" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "doBindArgHint" ((PCon "True") (PLit (LString "Unit"))) (ELit (LString "in an `Async` block, `liftIO (() => …)` of `async` makes a statement of an action that returns `Unit`; in any `defer` block it can be written `let _ = …`")))
(DFunDef false "doBindArgHint" ((PCon "False") (PLit (LString "Unit"))) (ELit (LString "a `Unit` statement belongs in a plain block, and inside a `do` block it is written `let _ = …`")))
(DFunDef false "doBindArgHint" (PWild (PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "bind a plain `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "` with `let` instead of `<-`"))))
(DTypeSig true "plainDoHelp" (TyCon "String"))
(DFunDef false "plainDoHelp" () (ELit (LString "no statement of this block is a `Thenable`, and a plain block runs its statements in order: write one, without the `do`")))
(DTypeSig true "thenableArgMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "thenableArgMsg" ((PVar "fn") (PVar "argTy")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "calleeLabel") (EVar "fn")))) (ELit (LString " needs a `Thenable` value here, such as an action, `Option` or `Result`, but got `"))) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DTypeSig true "thenableArgHint" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "thenableArgHint" ((PVar "argTy")) (EBinOp "++" (EBinOp "++" (ELit (LString "pass a `Thenable` value (for example `Some x` or `Ok x`) instead of the plain `")) (EApp (EVar "$core.display") (EVar "argTy"))) (ELit (LString "`"))))
(DTypeSig false "renderCallArg" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "renderCallArg" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "renderCallArg") (EVar "e")))
(DFunDef false "renderCallArg" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "renderCallArg") (EVar "e")))
(DFunDef false "renderCallArg" ((PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "renderCallArg" ((PCon "EWideLit" PWild PWild PWild (PVar "lx"))) (EApp (EVar "Some") (EVar "lx")))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LInt" (PVar "n")))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LBool" (PCon "True")))) (EApp (EVar "Some") (ELit (LString "True"))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LBool" (PCon "False")))) (EApp (EVar "Some") (ELit (LString "False"))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EVar "s")) (ELit (LString "\"")))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LChar" (PVar "c")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EVar "c")) (ELit (LString "'")))))
(DFunDef false "renderCallArg" ((PCon "ELit" (PCon "LByte" (PVar "n")))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "renderCallArg" ((PCon "EVar" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "renderCallArg" ((PCon "ERef" (PVar "n") PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "renderCallArg" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "renderCallArg" ((PCon "EDictAt" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "renderCallArg" ((PCon "EUnOp" (PLit (LString "-")) (PVar "e") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "-")) (EVar "$sec$s")))) (EApp (EVar "renderCallArg") (EVar "e"))))
(DFunDef false "renderCallArg" ((POr (PCon "ELit" PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EApp" PWild PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "EDoOrigin" PWild PWild))) (EVar "None"))
(DTypeSig true "renderCallArgs" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderCallArgs" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "renderCallArgs" ((PCons (PVar "e") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "renderCallArg") (EVar "e"))) (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "s") (EVar "$sec$s")))) (EApp (EVar "renderCallArgs") (EVar "rest"))))))
(DTypeSig true "nonExhaustiveMatchWarning" (TyCon "String"))
(DFunDef false "nonExhaustiveMatchWarning" () (ELit (LString "Warning: the arms of this match overlap in too many ways to check that they cover every value")))
(DTypeSig true "binderNonExhaustiveMsg" (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "binderNonExhaustiveMsg" ((PVar "ty") (PVar "witness")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: refutable binding pattern")) (EApp (EVar "$core.display") (EApp (EVar "tyOfMsg") (EVar "ty")))) (ELit (LString ": missing `"))) (EApp (EVar "$core.display") (EVar "witness"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "handle `")) (EApp (EVar "$core.display") (EVar "witness"))) (ELit (LString "` with a `match` or an `if let` instead of binding the pattern directly")))))
(DTypeSig true "unreachableArmWarning" (TyCon "String"))
(DFunDef false "unreachableArmWarning" () (ELit (LString "Warning: unreachable match arm; an earlier arm already covers this pattern")))
(DTypeSig true "unreachableAltWarning" (TyFun (TyCon "DeadAlt") (TyCon "String")))
(DFunDef false "unreachableAltWarning" ((PCon "DeadAlt" (PVar "nested") (PVar "k"))) (EBlock (DoLet false false (PVar "which") (EIf (EVar "nested") (ELit (LString "nested or-pattern")) (ELit (LString "or-pattern")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: unreachable ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " alternative "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "; earlier arms or alternatives already cover it"))))))
(DTypeSig true "tyOfMsg" (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyCon "String")))
(DFunDef false "tyOfMsg" ((PCon "None")) (ELit (LString "")))
(DFunDef false "tyOfMsg" ((PCon "Some" (PVar "k"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "tabKeyName") (EVar "k"))) (DoExpr (EIf (EApp (EVar "isTupleTyName") (EVar "t")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " on `")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`")))))))
(DTypeSig false "isTupleTyName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleTyName" ((PVar "t")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "stringLength") (EVar "t")) (ELit (LInt 7))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 7))) (EVar "t")) (ELit (LString "__tuple")))))
(DTypeSig true "existentialEscapeMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "existentialEscapeMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the existential authority `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EVar "name")))) (ELit (LString "` escapes the arm or clause that opened it; consume the value inside it, or return it repacked in its existential constructor"))))
(DTypeSig true "openedGoalMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "openedGoalMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "this call is at the existential authority `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EVar "name")))) (ELit (LString "`, and which instance it uses is left to the callers of the enclosing binding, which cannot name that authority; fix the types that choose the instance inside the arm or clause that opened it"))))
(DTypeSig true "closedVariableMsg" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "closedVariableMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the type settled here gives a value defined outside the enclosing binding a type that names ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString "a variable"))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "name")))) (ELit (LString " that binding leaves to its callers, and that value has one type; fix the types of this expression inside the binding, or return the value instead of storing it"))))
(DTypeSig true "partialExistentialUpdateMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "partialExistentialUpdateMsg" ((PVar "rname") (PVar "names")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "updating `")) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "` replaces a field under an existential authority binder, but the binder's fields "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "names")))) (ELit (LString " must change together; replace them all, or rebuild the record"))))
(DTypeSig true "existentialFieldReadMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "existentialFieldReadMsg" ((PVar "rname") (PVar "fname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the type of field `")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "` takes an authority that `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString "` hides, and reading a field does not open it; match on the value instead: `"))) (EApp (EVar "$core.display") (EVar "rname"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString " } => …`"))))
(DTypeSig true "letRecNonFunctionMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "letRecNonFunctionMsg" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "name")) (ELit (LString "` is bound by `let rec` but its right-hand side is not a function"))))
(DTypeSig true "localCyclicValueMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "localCyclicValueMsg" ((PVar "name") (PVar "path") (PVar "others")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` evaluates itself while it is bound, through `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " -> "))) (EVar "path")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "alsoCyclic") (EVar "others")))) (ELit (LString "; a local value is computed once, after the bindings it depends on, so it cannot depend on itself. Make it a function, `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = ...`, or move the recursive reference under a `defer` block or a lambda that computing `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` does not call"))))
(DTypeSig true "ambiguousShadowHelp" (TyCon "String"))
(DFunDef false "ambiguousShadowHelp" () (ELit (LString "bring only one of those interfaces into scope by importing the other module without naming its interface, or rename one of the methods")))
(DTypeSig true "shadowIfaceLabel" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "shadowIfaceLabel" ((PVar "ir")) (EMatch (EFieldAccess (EVar "ir") "irOrigin") (arm (PCon "OriginModule" (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "ir") "irName"))) (ELit (LString "` (from `"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`)")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "ir") "irName"))) (ELit (LString "`"))))))
(DTypeSig true "implHeadIndexMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implHeadIndexMsg" ((PVar "head") (PVar "written")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl head `")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` writes an `Authority` index, but an instance is chosen by the type's head and covers every index; write a name in the slot instead of `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))))
(DTypeSig true "implHeadQualifierMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "implHeadQualifierMsg" ((PVar "written")) (EBinOp "++" (EBinOp "++" (ELit (LString "impl head writes `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`, but an instance is chosen by the type's shape and states no authority: it holds at the unqualified type, where a qualified value is used with its qualifier forgotten; write the type without the qualifier"))))
(DTypeSig true "cohOverlapMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "cohOverlapMsg" ((PVar "iface") (PVar "xs") (PVar "ys")) (EMatch (EApp (EApp (EVar "cohPpPair") (EVar "xs")) (EVar "ys")) (arm (PTuple (PVar "s1") (PVar "s2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " can match the same type; make them disjoint or wrap one type in a newtype"))))))
(DTypeSig true "cohPreludeOverlapMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))))
(DFunDef false "cohPreludeOverlapMsg" ((PVar "iface") (PVar "xs") (PVar "ys")) (EMatch (EApp (EApp (EVar "cohPpPair") (EVar "xs")) (EVar "ys")) (arm (PTuple (PVar "s1") (PVar "s2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " and the prelude's "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " can match the same type; the prelude's impl cannot be replaced, so wrap the type in a newtype and implement "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for that"))))))
(DTypeSig true "cohIncomparableHelp" (TyCon "String"))
(DFunDef false "cohIncomparableHelp" () (ELit (LString "add an impl at the two heads' common instance so it is more specific than both, or make the two heads disjoint")))
(DTypeSig true "cohCrossModuleMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "cohCrossModuleMsg" ((PVar "iface") (PVar "mid1") (PVar "mid2")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "conflicting `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: defined in both `"))) (EApp (EVar "$core.display") (EVar "mid2"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "mid1"))) (ELit (LString "`"))))
(DTypeSig true "cohUnrelatedMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "cohUnrelatedMsg" ((PVar "iface") (PVar "xs") (PVar "ys") (PVar "mid1") (PVar "mid2")) (EMatch (EApp (EApp (EVar "cohPpPair") (EVar "xs")) (EVar "ys")) (arm (PTuple (PVar "s1") (PVar "s2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "overlapping impls of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " (defined in `"))) (EApp (EVar "$core.display") (EVar "mid2"))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EVar "mid1"))) (ELit (LString "`): neither "))) (EApp (EVar "$core.display") (EVar "s1"))) (ELit (LString " nor "))) (EApp (EVar "$core.display") (EVar "s2"))) (ELit (LString " is more specific than the other, and neither module imports the other, so each would pick its own impl for a type both match; import one module from the other and add an impl at the two heads' common instance there, or make the two heads disjoint"))))))
(DTypeSig true "superContextUndeclaredMsg" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "superContextUndeclaredMsg" ((PVar "subject") (PVar "derived") (PVar "superGoal") (PVar "pred") (PVar "predBare")) (EIf (EVar "derived") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` (derived) must provide its superinterface `"))) (EApp (EVar "$core.display") (EVar "superGoal"))) (ELit (LString "`, whose instance requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which the derived impl does not declare; a `deriving` clause takes no `requires`, so write the impl by hand with `requires "))) (EApp (EVar "$core.display") (EVar "predBare"))) (ELit (LString "`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` must provide its superinterface `"))) (EApp (EVar "$core.display") (EVar "superGoal"))) (ELit (LString "`, whose instance requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which the impl does not declare; add `requires "))) (EApp (EVar "$core.display") (EVar "predBare"))) (ELit (LString "` to the impl"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "superContextNoImplMsg" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "superContextNoImplMsg" ((PVar "subject") (PVar "derived") (PVar "superGoal") (PVar "pred") (PVar "predBare")) (EIf (EVar "derived") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` (derived) must provide its superinterface `"))) (EApp (EVar "$core.display") (EVar "superGoal"))) (ELit (LString "`, whose instance requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, and no impl provides it; add `impl "))) (EApp (EVar "$core.display") (EVar "predBare"))) (ELit (LString "`, and write the derived impl by hand if its `requires` must change"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "` must provide its superinterface `"))) (EApp (EVar "$core.display") (EVar "superGoal"))) (ELit (LString "`, whose instance requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, and no impl provides it; add `impl "))) (EApp (EVar "$core.display") (EVar "predBare"))) (ELit (LString "`"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "missingImplMethodMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "missingImplMethodMsg" ((PVar "iface") (PVar "tys") (PVar "methods")) (EBlock (DoLet false false (PTuple (PVar "noun") (PVar "them")) (EMatch (EVar "methods") (arm (PList (PVar "method")) () (ETuple (ELit (LString "method")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "`"))))) (arm PWild () (ETuple (ELit (LString "methods")) (ELit (LString "them")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "tys"))))) (ELit (LString "` is missing the "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "methods")))) (ELit (LString "; define "))) (EApp (EVar "$core.display") (EVar "them"))) (ELit (LString " in the impl"))))))
(DTypeSig true "ordinalSentinelMsg" (TyCon "String"))
(DFunDef false "ordinalSentinelMsg" () (ELit (LString "internal error: this module was checked with an unknown module ordinal, so the checks that read what is in scope for a module (written-type kinds, graded impl heads, coherence, interface cycles, phantom methods, superinterface existence) cannot say what is in scope here. This is a compiler bug, not a problem with this program — please report it. Those checks may be incomplete")))
(DTypeSig true "cyclicSuperIfaceMsg" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "cyclicSuperIfaceMsg" ((PVar "path")) (EBinOp "++" (ELit (LString "cyclic superinterface: ")) (EApp (EApp (EVar "joinWith") (ELit (LString " requires "))) (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "path")))))
(DTypeSig true "ambiguousOverlapMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "String")))))
(DFunDef false "ambiguousOverlapMsg" ((PVar "iface") (PVar "goals") (PVar "heads")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous instance for `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: the goal `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "goals")))) (ELit (LString "` matches "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EApp (EApp (EMethodRef "map") (EApp (EVar "headLabel") (EVar "iface"))) (EVar "heads"))))) (ELit (LString ", and "))) (EApp (EVar "$core.display") (EApp (EVar "noMinimumClause") (EApp (EVar "listLen") (EVar "heads"))))) (ELit (LString "; make them disjoint, or annotate this expression with a type only one of them matches"))))
(DTypeSig false "noMinimumClause" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "noMinimumClause" ((PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 2))) (ELit (LString "neither is more specific than the other")) (EIf (EVar "otherwise") (ELit (LString "none of them is more specific than all the others")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "joinAnd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinAnd" ((PList)) (ELit (LString "")))
(DFunDef false "joinAnd" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinAnd" ((PList (PVar "x") (PVar "y"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ""))))
(DFunDef false "joinAnd" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "headLabel" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String"))))
(DFunDef false "headLabel" ((PVar "iface") (PVar "tys")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppHeadArg")) (EVar "tys"))))) (ELit (LString "`"))))
(DTypeSig false "ppHeadArg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppHeadArg" ((PAs "t" (POr (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild)))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ")"))))
(DFunDef false "ppHeadArg" ((PVar "t")) (EApp (EVar "ppTyAtom") (EVar "t")))
(DTypeSig true "ambiguousImplMsg" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ambiguousImplMsg" ((PVar "iface")) (EApp (EApp (EVar "ambiguousAmongMsg") (EVar "iface")) (EListLit)))
(DTypeSig false "ambiguousAmongMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "String"))))
(DFunDef false "ambiguousAmongMsg" ((PVar "iface") (PVar "heads")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous instance for `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: the type here does not determine "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "whichImpl") (EVar "iface")) (EVar "heads")))) (ELit (LString "; add a type annotation"))))
(DTypeSig false "whichImpl" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "String"))))
(DFunDef false "whichImpl" ((PVar "iface") (PVar "heads")) (EMatch (EApp (EApp (EMethodRef "map") (EApp (EVar "headLabel") (EVar "iface"))) (EVar "heads")) (arm (PList (PVar "a") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "whether ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " or "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " applies")))) (arm (PList (PVar "a") (PVar "b") (PVar "c")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "which of ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " applies")))) (arm PWild () (ELit (LString "which impl applies")))))
(DTypeSig false "ambiguousGoalMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ambiguousGoalMsg" ((PVar "goal") (PVar "open") (PVar "which")) (EBlock (DoLet false false (PVar "named") (EApp (EVar "joinAnd") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "`"))))) (EVar "open")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous instance for `")) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString "`: nothing here fixes "))) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ", so the type does not determine "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString "; add a type annotation"))))))
(DTypeSig true "boundaryAmbiguityMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "String"))))))
(DFunDef false "boundaryAmbiguityMsg" ((PVar "iface") (PVar "args") (PVar "ids") (PVar "heads")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ids")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EVar "isUnboundTvar") (EVar "a"))))) (EVar "args")))) (EApp (EApp (EVar "ambiguousAmongMsg") (EVar "iface")) (EVar "heads")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "shown") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3)))) (EVar "args"))) (DoLet false false (PVar "open") (EApp (EVar "dedup") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "i")) (EApp (EApp (EVar "typeNameOf") (EVar "i")) (EFieldAccess (EVar "ctx") "value")))) (EVar "ids")))) (DoExpr (EApp (EApp (EApp (EVar "ambiguousGoalMsg") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "iface") (EVar "shown")))) (EVar "open")) (EApp (EApp (EVar "whichImpl") (EVar "iface")) (EVar "heads"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sigVarGoalMsg" (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))))))
(DFunDef false "sigVarGoalMsg" ((PVar "binder") (PVar "sigTvMaps") (PVar "sigVarIds") (PVar "iface") (PVar "hasOpen") (PVar "args")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "sigVarOwner") (EVar "sigTvMaps"))) (EApp (EVar "dedupI") (EVar "sigVarIds")))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "owners"))) (DoLet false false (PVar "pred") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EVar "named")))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args"))))) (ELit (LString "")))) (DoLet false false (PVar "vars") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "owner")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EApp (EVar "snd") (EVar "owner"))))) (ELit (LString "`"))))) (EVar "owners")))) (DoLet false false (PVar "orContext") (EIf (EVar "hasOpen") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " or add `")) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>`"))))) (DoExpr (EMatch (EVar "binder") (arm (POr (PCon "DeclaredBySignature") (PCon "DeclaredByMethod" PWild PWild)) () (EBlock (DoLet false false (PVar "member") (EMatch (EVar "owners") (arm (PCons (PTuple (PVar "m") PWild) PWild) () (EVar "m")) (arm (PList) () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the body of `")) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its signature does not declare and which only a specific "))) (EApp (EVar "$core.display") (EVar "vars"))) (ELit (LString " satisfies; write that type in the signature"))) (EApp (EVar "$core.display") (EVar "orContext"))) (ELit (LString "")))))) (arm (PCon "DeclaredByAnnotation" PWild) () (EBlock (DoLet false false (PVar "written") (EMatch (EVar "sigTvMaps") (arm (PCons (PTuple PWild (PVar "ty") PWild) PWild) () (EApp (EVar "ppTy") (EVar "ty"))) (arm (PList) () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this expression requires `")) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its annotation `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` does not declare and which only a specific "))) (EApp (EVar "$core.display") (EVar "vars"))) (ELit (LString " satisfies; write that type in the annotation"))) (EApp (EVar "$core.display") (EVar "orContext"))) (ELit (LString ""))))))))))
(DTypeSig false "sigVarOwner" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "sigVarOwner" ((PList) PWild) (EListLit))
(DFunDef false "sigVarOwner" ((PCons (PTuple (PVar "m") PWild (PVar "tvs")) (PVar "rest")) (PVar "id")) (EMatch (EApp (EApp (EVar "findTvName") (EVar "id")) (EVar "tvs")) (arm (PCon "Some" (PVar "n")) () (EListLit (ETuple (EVar "m") (ETuple (EVar "id") (EVar "n"))))) (arm (PCon "None") () (EApp (EApp (EVar "sigVarOwner") (EVar "rest")) (EVar "id")))))
(DTypeSig true "methodBodySubject" (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "methodBodySubject" ((PCon "ImplBody" PWild) (PVar "iface") (PVar "mname")) (EApp (EApp (EVar "implSubject") (EVar "iface")) (EVar "mname")))
(DFunDef false "methodBodySubject" ((PCon "DefaultBody") (PVar "iface") (PVar "mname")) (EApp (EApp (EVar "defaultSubject") (EVar "iface")) (EVar "mname")))
(DTypeSig true "methodBodyLaunderMsg" (TyFun (TyCon "MethodBodyKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))))
(DFunDef false "methodBodyLaunderMsg" ((PCon "ImplBody" PWild) (PVar "iface") (PVar "mname") (PVar "escaping")) (EApp (EApp (EApp (EVar "effectLaunderMsg") (EVar "iface")) (EVar "mname")) (EVar "escaping")))
(DFunDef false "methodBodyLaunderMsg" ((PCon "DefaultBody") (PVar "iface") (PVar "mname") (PVar "escaping")) (EApp (EApp (EVar "defaultEffectLaunderMsg") (EApp (EApp (EVar "defaultSubject") (EVar "iface")) (EVar "mname"))) (EVar "escaping")))
(DTypeSig false "effectLaunderMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "effectLaunderMsg" ((PVar "iface") (PVar "mname") (PVar "escaping")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "effect laundering in impl of `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: the body performs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString ">, which no argument sources and the method's row does not declare; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString "> in the method's row, or perform it through an argument"))))
(DTypeSig true "aliasesHeadRowMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "aliasesHeadRowMsg" ((PVar "subject") (PVar "mty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " identifies a method effect variable with the instance head's own effect-row parameter, which the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` keeps distinct; keep the method's effect variable independent of the head's"))))
(DTypeSig false "implSubject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implSubject" ((PVar "iface") (PVar "mname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl of `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`"))))
(DTypeSig false "defaultSubject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "defaultSubject" ((PVar "iface") (PVar "mname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "default body of `")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`"))))
(DTypeSig true "narrowsImplHeadMsg" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "narrowsImplHeadMsg" ((PVar "subject") (PTuple (PVar "types") (PVar "rows")) (PVar "head")) (EBlock (DoLet false false (PVar "narrowed") (EBinOp "++" (EVar "types") (EVar "rows"))) (DoLet false false (PTuple (PVar "kind") (PVar "instance")) (EMatch (ETuple (EVar "types") (EVar "rows")) (arm (PTuple PWild (PList)) () (ETuple (ELit (LString "type ")) (ELit (LString "type")))) (arm (PTuple (PList) PWild) () (ETuple (ELit (LString "effect ")) (ELit (LString "effect row")))) (arm PWild () (ETuple (ELit (LString "")) (ELit (LString "type and effect row")))))) (DoLet false false (PVar "place") (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "narrowed")) (ELit (LInt 1))) (ELit (LString "its")) (ELit (LString "their")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " fixes the instance-head "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "tyVarNoun") (EVar "narrowed")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "narrowed")))) (ELit (LString ", but the impl is declared for every "))) (EApp (EVar "$core.display") (EVar "instance"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " place; narrow the head to `"))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "`, or make the body parametric in "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "narrowed")))) (ELit (LString ""))))))
(DTypeSig true "indexEagerMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "indexEagerMsg" ((PVar "subject") (PVar "evar")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " performs the effect variable <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> at call time, but the signature charges <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> only in a result index, `f "))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString " ...`; defer it under the container's own <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> thunk, or charge the method's arrow, `-> <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> ...`"))))
(DTypeSig false "tyVarNoun" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "tyVarNoun" ((PList PWild)) (ELit (LString "variable")))
(DFunDef false "tyVarNoun" (PWild) (ELit (LString "variables")))
(DTypeSig true "pinsTyvarMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "pinsTyvarMsg" ((PVar "subject") (PVar "mty") (PVar "pinned")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " pins the method's quantified type "))) (EApp (EVar "$core.display") (EApp (EVar "tyVarNoun") (EVar "pinned")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "pinned")))) (ELit (LString ", which the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` leaves to the caller; make the body parametric in "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "pinned")))) (ELit (LString ""))))
(DTypeSig true "uncoveredGoalMsg" (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))))
(DFunDef false "uncoveredGoalMsg" ((PVar "binder") (PVar "varMaps") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "sigVarOwner") (EVar "varMaps"))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "owners"))))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args"))) (DoLet false false (PVar "pred") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "iface") (EVar "rendered")))) (DoExpr (EMatch (EVar "binder") (arm (PCon "DeclaredBySignature") () (EBlock (DoLet false false (PVar "member") (EMatch (EVar "owners") (arm (PCons (PTuple (PVar "m") PWild) PWild) () (EVar "m")) (arm (PList) () (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "lowerTypeNote") (EVar "rendered")) (arm (PLit (LString "")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the body of `")) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its signature does not declare; add `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>`")))) (arm (PVar "note") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the body of `")) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "` requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its signature does not declare"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))))))) (arm (PCon "DeclaredByAnnotation" PWild) () (EBlock (DoLet false false (PVar "written") (EMatch (EVar "varMaps") (arm (PCons (PTuple PWild (PVar "ty") PWild) PWild) () (EApp (EVar "ppTy") (EVar "ty"))) (arm (PList) () (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "lowerTypeNote") (EVar "rendered")) (arm (PLit (LString "")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this expression requires `")) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its annotation `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` does not declare; add `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>`")))) (arm (PVar "note") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this expression requires `")) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which its annotation `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` does not declare"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))))))) (arm (PCon "DeclaredByMethod" (PVar "subject") (PVar "mty")) () (EMatch (ETuple (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EVar "args")) (EVar "rendered")) (arm (PTuple (PList (PCon "TVar" PWild)) (PList (PVar "vname"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` on the method's quantified type variable `"))) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "`, which the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` does not; add `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>` to the method's signature")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` does not; add `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString " =>` to the method's signature"))))))))))
(DTypeSig true "undecidedGoalMsg" (TyFun (TyCon "DeclaringBinder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String"))))))
(DFunDef false "undecidedGoalMsg" ((PVar "binder") (PVar "varMaps") (PVar "iface") (PVar "vectors")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "sigVarOwner") (EVar "varMaps"))) (EApp (EVar "dedupI") (EApp (EApp (EDictApp "flatMap") (EApp (EDictApp "flatMap") (EVar "monoUnboundIds"))) (EVar "vectors"))))) (DoLet false false (PVar "subject") (EMatch (ETuple (EVar "binder") (EVar "owners")) (arm (PTuple (PCon "DeclaredByAnnotation" PWild) PWild) () (ELit (LString "this expression"))) (arm (PTuple (PCon "DeclaredByMethod" (PVar "subject") PWild) PWild) () (EVar "subject")) (arm (PTuple (PCon "DeclaredBySignature") (PCons (PTuple (PVar "member") PWild) PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "the body of `")) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "`")))) (arm (PTuple (PCon "DeclaredBySignature") (PList)) () (ELit (LString "the body"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "undecidedPredicateMsg") (EVar "subject")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "owners"))) (EVar "iface")) (EVar "vectors")))))
(DTypeSig true "undecidedPredicateMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "String"))))))
(DFunDef false "undecidedPredicateMsg" ((PVar "subject") (PVar "named") (PVar "iface") (PVar "vectors")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EVar "named")))) (DoLet false false (PVar "fresh") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "rendered") (ELam ((PVar "args")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "iface") (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "names")) (EVar "fresh")) (ELit (LInt 3))) (EVar "args")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " can be answered by "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and by "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "rendered") (EVar "v")))) (ELit (LString "`"))))) (EVar "vectors"))))) (ELit (LString ", which differ only in an effect row or an authority, and nothing here says which one is meant; state only one of them, or give the value a type that writes that row or authority out"))))))
(DTypeSig true "undeclaredImplPrerequisiteMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "undeclaredImplPrerequisiteMsg" ((PVar "subject") (PVar "oiface") (PVar "vname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "oiface"))) (ELit (LString "` on the instance-head type variable `"))) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "`, which the impl does not declare; add `requires "))) (EApp (EVar "$core.display") (EVar "oiface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "` to the impl"))))
(DTypeSig true "implGoalFixesHeadMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "implGoalFixesHeadMsg" ((PVar "subject") (PVar "pred") (PVar "fixed")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "`, which fixes the instance-head type "))) (EApp (EVar "$core.display") (EApp (EVar "tyVarNoun") (EVar "fixed")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "fixed")))) (ELit (LString "; make the body parametric in "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "fixed")))) (ELit (LString ""))))
(DTypeSig true "undeclaredImplPredicateMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "undeclaredImplPredicateMsg" ((PVar "subject") (PVar "pred")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " requires `"))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "` on the instance head's type variables, which the impl does not declare; add `requires "))) (EApp (EVar "$core.display") (EVar "pred"))) (ELit (LString "` to the impl"))))
(DTypeSig true "collapsesTyvarsMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "collapsesTyvarsMsg" ((PVar "subject") (PVar "mty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " identifies quantified type variables that the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` keeps distinct; keep them independent in the body"))))
(DTypeSig false "defaultEffectLaunderMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))
(DFunDef false "defaultEffectLaunderMsg" ((PVar "subject") (PVar "escaping")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " launders an effect: the body performs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString ">, which no argument sources and the method's row does not declare; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString "> in the method's row, or perform it through an argument"))))
(DTypeSig true "collapsesEffvarsMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "collapsesEffvarsMsg" ((PVar "subject") (PVar "mty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " identifies effect variables that the declared type `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` keeps distinct; keep the body's effects on the variable the signature declares at each position"))))
(DTypeSig true "effVarLaunderMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))
(DFunDef false "effVarLaunderMsg" ((PVar "subject") (PVar "evar") (PVar "escaping")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " launders an effect: the body performs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString "> inside the effect variable <"))) (EApp (EVar "$core.display") (EVar "evar"))) (ELit (LString "> at a position whose declared row does not include it; declare <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "escaping")))) (ELit (LString "> at that position, or perform it through an argument"))))
(DTypeSig true "effectEscapeMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))))))
(DFunDef false "effectEscapeMsg" ((PVar "here") (PVar "name") (PVar "declared") (PVar "tail") (PVar "extras")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` performs <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "extras")))) (ELit (LString "> but its signature allows only "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderDeclaredRow") (EVar "declared")) (EVar "tail")))) (ELit (LString "; add <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "extras")))) (ELit (LString "> to the declared row"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "sharedLabelClause") (EVar "here")) (ELit (LString "performed one"))) (EVar "extras")) (ELit (LString "allowed one"))) (EVar "declared")))) (ELit (LString ""))))
(DTypeSig true "signatureRowHelp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))))))
(DFunDef false "signatureRowHelp" (PWild (PVar "name") (PList) (PVar "extras") (PCon "None") (PCon "Some" (PTuple (PVar "head") (PVar "row")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature declares no effects before its result: `"))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString "` is what running the `"))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` performs, and `<"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString ">` is performed while making it; write `<"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString ">` before the result type, or "))) (EApp (EVar "$core.display") (EApp (EVar "insideText") (EVar "head")))) (ELit (LString ", or leave the signature off"))))
(DFunDef false "signatureRowHelp" (PWild (PVar "name") (PList) (PVar "extras") (PCon "None") (PCon "None")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature declares no effects; write `<"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString ">` before its result type, or leave the signature off"))))
(DFunDef false "signatureRowHelp" (PWild (PVar "name") (PList) (PVar "extras") (PCon "Some" (PVar "row")) PWild) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature declares no effects; write `<"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EApp (EVar "atomsAsWritten") (EVar "extras"))))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString ">` before its result type, `| "))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString "` for what an argument it runs performs, or leave the signature off"))))
(DFunDef false "signatureRowHelp" ((PVar "here") (PVar "name") (PVar "declared") (PVar "extras") PWild PWild) (EMatch (EApp (EApp (EVar "sharedLabel") (EVar "extras")) (EVar "declared")) (arm (PCon "Some" (PTuple PWild (PVar "y"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "y")))) (ELit (LString "` in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature is the one from "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "labelOriginPhrase") (EVar "here")) (EVar "y")))) (ELit (LString "; leave the signature off, or move `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` to a module where `"))) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "y")))) (ELit (LString "` is the performed one")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`'s signature declares <"))) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "declared")))) (ELit (LString ">, and a signature names every effect its body performs"))))))
(DTypeSig false "insideText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "insideText" ((PLit (LString "Async"))) (ELit (LString "make the call a step of the `Async`, as in `liftIO (_ => ...)`")))
(DFunDef false "insideText" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString "make the call inside the `")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "`"))))
(DTypeSig true "unknownValueClause" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String"))))
(DFunDef false "unknownValueClause" ((PVar "extras") (PVar "declared")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EVar "filterList") (EBinOp "<<" (EVar "authIsTop") (EVar "atomAuth"))) (EVar "extras"))) (DoLet false false (PVar "bounded") (EApp (EApp (EDictApp "find") (ELam ((PVar "y")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "y")))) (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EBinOp "==" (EApp (EVar "atomKey") (EVar "x")) (EApp (EVar "atomKey") (EVar "y"))))) (EVar "whole"))))) (EVar "declared"))) (DoExpr (EMatch (EVar "bounded") (arm (PCon "Some" (PVar "y")) ((GBool (EApp (EApp (EDictApp "any") (EVar "isStarPattern")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "authConsts") (EApp (EVar "atomAuth") (EVar "y"))))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EListLit (EVar "y"))))) (ELit (LString "` holds every text but the empty one, so write `"))) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "y")))) (ELit (LString "` with no parameter for a value of no known authority")))) (arm (PCon "Some" (PVar "y")) () (EBlock (DoLet false false (PVar "atom") (EApp (EVar "renderAtoms") (EListLit (EVar "y")))) (DoLet false false (PVar "example") (EIf (EApp (EApp (EVar "S.contains") (ELit (LString ", "))) (EVar "atom")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", as in `name : String @(")) (EApp (EVar "$core.display") (EVar "atom"))) (ELit (LString ")`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "; a bound is kept only where the value is known: write it as a literal in the call, or sign the name that holds it")) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString "")))))) (arm (PCon "None") () (ELit (LString "")))))))
(DTypeSig true "hostLabelHiddenHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "hostLabelHiddenHelp" ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the language's own `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` can be written only in a module that neither declares nor imports another `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig true "renderDeclaredRow" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderDeclaredRow" ((PVar "declared") (PList)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "declared")))) (ELit (LString ">"))))
(DFunDef false "renderDeclaredRow" ((PList) (PVar "tails")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))) (ELit (LString ">"))))
(DFunDef false "renderDeclaredRow" ((PVar "declared") (PVar "tails")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EVar "renderAtoms") (EVar "declared")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")))) (ELit (LString ">"))))
(DTypeSig true "sigOverExpansiveMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))))
(DFunDef false "sigOverExpansiveMsg" ((PVar "name") (PVar "ty") (PVar "evaluated")) (EBlock (DoLet false false (PVar "why") (EMatch (EVar "evaluated") (arm (PCon "Some" (PVar "ref")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ": `")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` is evaluated once, at the instance its type selects, and every use of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` shares the result")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is polymorphic (`"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "`) but its body is not a value, so it cannot be generalized"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "; give `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` a parameter or declare a monomorphic type"))))))
(DTypeSig true "contextOverExpansiveMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "contextOverExpansiveMsg" ((PVar "name") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` writes a context (`"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "`), so each use passes it a dictionary, but its body is not a value and is evaluated once; leave the context out of the signature or give `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` a parameter"))))
(DTypeSig true "mainContextMsg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "mainContextMsg" ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `main` writes a context (`")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "`), but nothing passes `main` a dictionary; leave the context out of the signature"))))
(DTypeSig true "sigTooGeneralMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "String"))))
(DFunDef false "sigTooGeneralMsg" ((PVar "name") (PVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is more general than its body: `"))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "` claims type variables that inference makes the same type"))))
(DTypeSig true "groundedSigVarMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "groundedSigVarMsg" ((PVar "vname") (PVar "name") (PVar "actual")) (EMatch (EApp (EVar "lowerTypeNote") (EListLit (EVar "vname"))) (arm (PLit (LString "")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "` in the signature of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` must remain universal, but the body requires `"))) (EApp (EVar "$core.display") (EVar "actual"))) (ELit (LString "`; write that type in the signature or make the body work for every `"))) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "`")))) (arm (PVar "note") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "` in the signature of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` must remain universal, but the body requires `"))) (EApp (EVar "$core.display") (EVar "actual"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))))
(DTypeSig true "siblingSharedSigVarMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "siblingSharedSigVarMsg" ((PVar "vname") (PVar "name") (PVar "sibling")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type variable `")) (EApp (EVar "$core.display") (EVar "vname"))) (ELit (LString "` in the signature of `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` must remain universal, but the zero-argument sibling `"))) (EApp (EVar "$core.display") (EVar "sibling"))) (ELit (LString "` shares it and is evaluated once; give `"))) (EApp (EVar "$core.display") (EVar "sibling"))) (ELit (LString "` a parameter or declare its monomorphic type"))))
(DTypeSig true "escapedSigVarsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "escapedSigVarsMsg" ((PVar "name") (PVar "escaped")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the signature of `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` leaves "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "escaped")))) (ELit (LString " to its caller, but "))) (EApp (EVar "$core.display") (EApp (EVar "escapedRemedy") (EVar "escaped")))) (ELit (LString ""))))
(DTypeSig true "escapedMethodVarsMsg" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "escapedMethodVarsMsg" ((PVar "subject") (PVar "mty") (PVar "escaped")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the declared type `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "mty")))) (ELit (LString "` leaves "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "escaped")))) (ELit (LString " to its caller, but the "))) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString " does not: "))) (EApp (EVar "$core.display") (EApp (EVar "escapedRemedy") (EVar "escaped")))) (ELit (LString ""))))
(DTypeSig true "escapedHeadVarsMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "escapedHeadVarsMsg" ((PVar "iface") (PVar "escaped")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` impl is declared for every "))) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "escaped")))) (ELit (LString ", but "))) (EApp (EVar "$core.display") (EApp (EVar "escapedRemedy") (EVar "escaped")))) (ELit (LString ""))))
(DTypeSig false "escapedRemedy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "escapedRemedy" ((PVar "escaped")) (EBinOp "++" (EBinOp "++" (ELit (LString "its body passes ")) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "escaped")))) (ELit (LString " to a value that is evaluated once and has one type for the whole program; give that value a parameter, or write the one type here"))))
(DTypeSig true "boxedLitPatMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "boxedLitPatMsg" ((PVar "tag") (PVar "lit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the literal pattern `")) (EApp (EVar "$core.display") (EVar "lit"))) (ELit (LString "` cannot match "))) (EApp (EVar "$core.display") (EIf (EApp (EVar "isI64Head") (EVar "tag")) (ELit (LString "an")) (ELit (LString "a"))))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "`; compare in a guard instead"))))
(DTypeSig true "boxedLitPatHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "boxedLitPatHelp" ((PVar "lit")) (EBinOp "++" (EBinOp "++" (ELit (LString "compare in a guard instead: `x if x == ")) (EApp (EVar "$core.display") (EVar "lit"))) (ELit (LString "`"))))
(DTypeSig true "annotationRowMsg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "annotationRowMsg" ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "the row of `")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "ty")))) (ELit (LString "` bounds nothing here: a row bounds the calls of a function, and the annotated expression is not one; write the row on the signature of the function around it, or annotate a function and call it"))))
(DTypeSig true "annotTooGeneralMsg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "annotTooGeneralMsg" ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "type annotation `")) (EApp (EVar "ppTy") (EVar "ty"))) (ELit (LString "` is more polymorphic than the expression: a type variable in it is a specific type, or two of its variables are the same type"))))
(DTypeSig true "ambigReexportMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ambigReexportMsg" ((PVar "n") (PVar "depId") (PVar "mids")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous `")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` imported from `"))) (EApp (EVar "$core.display") (EVar "depId"))) (ELit (LString "`: defined in both "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "mids"))))) (ELit (LString ""))))
(DTypeSig true "ambigReexportHelp" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ambigReexportHelp" ((PVar "n") (PVar "depId") (PVar "mids")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "depId"))) (ELit (LString "` re-exports more than one `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`; import the definition you mean directly, as in `import "))) (EApp (EVar "$core.display") (EApp (EVar "firstMid") (EVar "mids")))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "}`"))))
(DTypeSig true "ambiguousAliasUseMsg" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ambiguousAliasUseMsg" ((PVar "k") (PVar "n") (PVar "mids")) (EBlock (DoLet false false (PVar "through") (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "k")) (arm (PList (PVar "a") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString " through the alias `")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "`")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ambiguous occurrence: `")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` is bound"))) (EApp (EVar "$core.display") (EVar "through"))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " declarations, in "))) (EApp (EVar "$core.display") (EApp (EVar "joinAnd") (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "mids"))))) (ELit (LString ", and this use does not pick one; import the one you mean from its declaring module under a member alias instead"))))))
(DTypeSig false "firstMid" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstMid" ((PCons (PVar "m") PWild)) (EVar "m"))
(DFunDef false "firstMid" ((PList)) (ELit (LString "<module>")))
(DTypeSig true "locGoalKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "locGoalKey" ((PCon "None")) (ELit (LString "")))
(DFunDef false "locGoalKey" ((PCon "Some" (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sl")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "el")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ec")))) (ELit (LString ""))))
(DTypeSig false "allDigits" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "allDigits" ((PVar "n")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 0))) (EApp (EApp (EVar "allDigitsFrom") (EApp (EVar "stringToChars") (EVar "n"))) (ELit (LInt 0)))))
(DTypeSig false "allDigitsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allDigitsFrom" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))) (EApp (EApp (EVar "allDigitsFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "backticked" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "backticked" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "`"))))
(DTypeSig true "appSpineName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "appSpineName" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appSpineName") (EVar "e")))
(DFunDef false "appSpineName" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "appSpineName") (EVar "e")))
(DFunDef false "appSpineName" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "appSpineName") (EVar "e")))
(DFunDef false "appSpineName" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "appSpineName") (EVar "f")))
(DFunDef false "appSpineName" ((PCon "EVar" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" ((PCon "ERef" (PVar "n") PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" ((PCon "EVarAt" (PVar "n") PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" ((PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" ((PCon "EDictAt" (PVar "n") PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "appSpineName" (PWild) (EVar "None"))
(DTypeSig true "ordinalWord" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "ordinalWord" ((PLit (LInt 0))) (ELit (LString "first")))
(DFunDef false "ordinalWord" ((PLit (LInt 1))) (ELit (LString "second")))
(DFunDef false "ordinalWord" ((PLit (LInt 2))) (ELit (LString "third")))
(DFunDef false "ordinalWord" ((PLit (LInt 3))) (ELit (LString "fourth")))
(DFunDef false "ordinalWord" ((PLit (LInt 4))) (ELit (LString "fifth")))
(DFunDef false "ordinalWord" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "th"))))
(DTypeSig true "noImplFoundMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "noImplFoundMsg" ((PVar "iface") (PList (PVar "arg"))) (EIf (EApp (EVar "isUnboundTvar") (EVar "arg")) (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for any type"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "unqualified") (EVar "arg")))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "noImplFoundMsg" ((PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "plain") (EApp (EApp (EMethodRef "map") (EVar "unqualified")) (EVar "args"))) (DoLet false true (PVar "distinct") (ELam ((PVar "ts")) (EApp (EVar "listLen") (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "ppMono")) (EVar "ts")))))) (DoLet false false (PVar "shown") (EIf (EBinOp "==" (EApp (EVar "distinct") (EVar "plain")) (EApp (EVar "distinct") (EVar "args"))) (EVar "plain") (EVar "args"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "shown")))) (ELit (LString ""))))))
(DTypeSig true "noImplAdvice" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "noImplAdvice" ((PVar "iface") (PVar "needed") (PVar "n") (PVar "applied") (PVar "homes")) (ELetGroup ((lgb "place" (clause () (EIf (EApp (EVar "isEmptyL") (EVar "homes")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " or "))) (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EVar "homes"))))) (ELit (LString "")))))) (lgb "written" (clause () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "write `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "implHeadText") (EVar "n")) (EVar "applied")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "")))))) (EIf (EApp (EVar "derivableIface") (EVar "iface")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add `deriving (")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ")` to `"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` or "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString ""))) (EIf (EVar "otherwise") (EMatch (EVar "needed") (arm (PCon "Some" (PVar "line")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` and "))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "written"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "otherIfaceNote" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "otherIfaceNote" ((PVar "other") (PVar "args") (PVar "method")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "ppPredArgsShared") (EVar "args")))) (ELit (LString "` implements `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`, a different interface that also declares `"))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "`"))))
(DTypeSig true "deferredTwinAdvice" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "deferredTwinAdvice" ((PVar "iface") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "` implements `Deferred"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`, not `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EVar "deferredSpelling") (EVar "iface")))) (ELit (LString ""))))
(DTypeSig false "deferredSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "deferredSpelling" ((PLit (LString "Thenable"))) (ELit (LString "write a `defer` block for `do`, and `deferThen` for `andThen`")))
(DFunDef false "deferredSpelling" ((PLit (LString "Applicative"))) (ELit (LString "write `deferPure` for `pure`, and `deferAp` for `ap`")))
(DFunDef false "deferredSpelling" (PWild) (ELit (LString "write `deferMap` for `map`")))
(DTypeSig true "noImplImportAdvice" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "noImplImportAdvice" ((PVar "iface") (PVar "n") (PVar "home")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "`, which declares `impl "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DTypeSig true "appliedArgs" (TyFun (TyCon "Mono") (TyCon "Int")))
(DFunDef false "appliedArgs" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "a") PWild) () (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "appliedArgs") (EVar "a")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "appliedArgs") (EVar "a"))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "implHeadText" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "implHeadText" ((PVar "n") (PVar "applied")) (EIf (EBinOp "<=" (EVar "applied") (ELit (LInt 0))) (EVar "n") (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "take") (EVar "applied")) (EVar "missingArgNames"))))) (ELit (LString ")"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "derivableIface" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "derivableIface" ((PVar "iface")) (EApp (EApp (EVar "contains") (EVar "iface")) (EListLit (ELit (LString "Eq")) (ELit (LString "Ord")) (ELit (LString "Debug")) (ELit (LString "Display")) (ELit (LString "Generic")))))
(DTypeSig true "tupleImplArity" (TyCon "Int"))
(DFunDef false "tupleImplArity" () (ELit (LInt 5)))
(DTypeSig true "tupleImplIface" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "tupleImplIface" ((PVar "iface")) (EApp (EApp (EVar "contains") (EVar "iface")) (EListLit (ELit (LString "Eq")) (ELit (LString "Ord")) (ELit (LString "Debug")) (ELit (LString "Display")) (ELit (LString "Hashable")) (ELit (LString "Arbitrary")))))
(DTypeSig true "tupleImplLimitHint" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "tupleImplLimitHint" ((PVar "iface") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the prelude's `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` impls for tuples stop at "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "tupleImplArity")))) (ELit (LString " elements and this tuple has "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "; keep the values in a record with `deriving ("))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ")`, or nest a tuple"))))
(DTypeSig false "quotedNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "quotedNames" ((PVar "names")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EVar "n")) (ELit (LString "`"))))) (EVar "names"))))
(DTypeSig true "locKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "locKey" ((PCon "None")) (ELit (LString "")))
(DFunDef false "locKey" ((PCon "Some" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ""))))
(DTypeSig true "locWithin" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "locWithin" ((PCon "Loc" (PVar "outerFile") (PVar "l1") (PVar "c1") (PVar "l2") (PVar "c2")) (PCon "Loc" (PVar "file") (PVar "la") (PVar "ca") (PVar "lb") (PVar "cb"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EBinOp "<" (EVar "l1") (EVar "la")) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "la")) (EBinOp "<=" (EVar "c1") (EVar "ca")))) (EBinOp "||" (EBinOp "<" (EVar "lb") (EVar "l2")) (EBinOp "&&" (EBinOp "==" (EVar "lb") (EVar "l2")) (EBinOp "<=" (EVar "cb") (EVar "c2"))))) (EBinOp "==" (EVar "outerFile") (EVar "file"))))
(DTypeSig true "startKey" (TyFun (TyCon "Loc") (TyCon "Int")))
(DFunDef false "startKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EBinOp "+" (EBinOp "*" (EVar "line") (ELit (LInt 65536))) (EVar "col")))
(DTypeSig true "msgAtKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String"))))
(DFunDef false "msgAtKey" ((PVar "msg") (PVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\t@@\t"))) (EApp (EVar "$core.display") (EApp (EVar "locKey") (EVar "at")))) (ELit (LString ""))))
(DTypeSig true "writtenNames" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "writtenNames" ((PVar "text")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "text")) (arm (PList (PVar "only")) () (EVar "only")) (arm (PVar "parts") () (EApp (EVar "dropRenameSuffixes") (EVar "parts")))))
(DTypeSig false "dropRenameSuffixes" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "dropRenameSuffixes" ((PList)) (ELit (LString "")))
(DFunDef false "dropRenameSuffixes" ((PList (PVar "a"))) (EVar "a"))
(DFunDef false "dropRenameSuffixes" ((PCons (PVar "a") (PCons PWild (PCons PWild (PCons (PVar "n") (PCons (PVar "lb") (PVar "more"))))))) (EIf (EBinOp "&&" (EApp (EVar "allDigits") (EVar "n")) (EApp (EApp (EVar "startsWith") (ELit (LString "lb"))) (EVar "lb"))) (EBinOp "++" (EVar "a") (EApp (EVar "dropRenameSuffixes") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "lb"))) (EVar "lb")) (EVar "more")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "dropRenameSuffixes" ((PCons (PVar "a") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EApp (EVar "dropRenameSuffixes") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig true "writtenDiag" (TyFun (TyCon "TcDiag") (TyCon "TcDiag")))
(DFunDef false "writtenDiag" ((PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EApp (EVar "writtenNames") (EVar "msg"))) (EApp (EApp (EMethodRef "map") (EVar "writtenNames")) (EVar "help"))) (EVar "fix")) (EVar "behind")))
(DTypeSig true "findTupleCand" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "findTupleCand" ((PVar "key") (PVar "cands")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "res") (PVar "help") (PVar "fix"))) (EIf (EBinOp "==" (EApp (EVar "ppMono") (EApp (EVar "normalize") (EVar "res"))) (EVar "key")) (EApp (EVar "Some") (ETuple (EVar "help") (EVar "fix"))) (EVar "None")))) (EVar "cands")))
(DTypeSig false "prependFinding" (TyFun (TyCon "DiagCode") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))))
(DFunDef false "prependFinding" (PWild PWild PWild (PCon "None") (PVar "ds")) (EVar "ds"))
(DFunDef false "prependFinding" ((PVar "code") (PVar "sev") (PVar "help") (PCon "Some" (PVar "found")) (PVar "ds")) (EBinOp "::" (EApp (EVar "writtenDiag") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EFieldAccess (EVar "found") "cfAt")) (EFieldAccess (EVar "found") "cfMessage")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))) (EVar "ds")))
(DTypeSig true "prependConflict" (TyFun (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))
(DFunDef false "prependConflict" () (EApp (EApp (EApp (EVar "prependFinding") (EVar "TConflictingImpl")) (ELit (LInt 1))) (EVar "None")))
(DTypeSig true "prependIncomparable" (TyFun (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))
(DFunDef false "prependIncomparable" () (EApp (EApp (EApp (EVar "prependFinding") (EVar "WIncomparableImpls")) (ELit (LInt 2))) (EApp (EVar "Some") (EVar "cohIncomparableHelp"))))
(DTypeSig true "isIncomparable" (TyFun (TyCon "TcDiag") (TyCon "Bool")))
(DFunDef false "isIncomparable" ((PVar "d")) (EBinOp "==" (EApp (EVar "tcCode") (EVar "d")) (EVar "WIncomparableImpls")))
(DTypeSig true "foundIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "CohFinding")) (TyApp (TyCon "Option") (TyCon "CohFinding")))))
(DFunDef false "foundIn" ((PVar "mid") (PCon "Some" (PVar "found"))) (EIf (EBinOp "==" (EFieldAccess (EVar "found") "cfModule") (EVar "mid")) (EApp (EVar "Some") (EVar "found")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "foundIn" (PWild PWild) (EVar "None"))
(DTypeSig true "dropAmbiguity" (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))
(DFunDef false "dropAmbiguity" () (EApp (EVar "filterList") (ELam ((PVar "d")) (EBinOp "/=" (EApp (EVar "tcCode") (EVar "d")) (EVar "TAmbiguousInstance")))))
(DTypeSig true "topLevelEffectMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "topLevelEffectMsg" ((PVar "name") (PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "top-level value `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` performs "))) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString " when it is initialised; a top-level value is initialised once at startup and must have an empty effect row. Make it a function, `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = ...`, and call `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " ()` where it is read"))))
(DTypeSig true "openExportMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "openExportMsg" ((PVar "name") (PVar "shown") (PVar "owner")) (EBlock (DoLet false false (PVar "whose") (EIf (EBinOp "==" (EVar "owner") (EVar "name")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", which belongs to the value `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exported binding `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has the type `"))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "`, and nothing in this module determines the part shown as `_`"))) (EApp (EVar "$core.display") (EVar "whose"))) (ELit (LString "; an importing module cannot determine it"))))))
(DTypeSig true "openExportHelp" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "openExportHelp" ((PVar "owner") (PVar "shown") (PVar "isFunction")) (EBlock (DoLet false false (PVar "typed") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "t")) (EBinOp "++" (EBinOp "++" (ELit (LString ", whose type here is `")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`,"))))) (EVar "shown"))) (DoLet false false (PVar "parameter") (EIf (EVar "isFunction") (EBinOp "++" (EBinOp "++" (ELit (LString ". If `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "` should work at every type, give it a parameter instead"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "give `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "typed"))) (ELit (LString " a type signature that says what stands at each `_`"))) (EApp (EVar "$core.display") (EVar "parameter"))) (ELit (LString ""))))))
(DTypeSig true "cyclicValueMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "cyclicValueMsg" ((PVar "name") (PVar "path") (PVar "others")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "top-level value `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` evaluates itself while it is initialised, through `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " -> "))) (EVar "path")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "alsoCyclic") (EVar "others")))) (ELit (LString "; a top-level value is initialised once, in dependency order, so it cannot depend on itself"))))
(DTypeSig false "alsoCyclic" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "alsoCyclic" ((PList)) (ELit (LString "")))
(DFunDef false "alsoCyclic" ((PList (PVar "other"))) (EBinOp "++" (EBinOp "++" (ELit (LString ", and so does `")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`"))))
(DFunDef false "alsoCyclic" ((PVar "others")) (EBinOp "++" (EBinOp "++" (ELit (LString ", and so do ")) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "others")))) (ELit (LString ""))))
(DTypeSig false "parserHead" (TyCon "HeadKey"))
(DFunDef false "parserHead" () (EApp (EApp (EVar "headKeyOfCon") (EApp (EVar "OriginModule") (ELit (LString "parser")))) (ELit (LString "ParserE"))))
(DTypeSig true "cyclicValueHelp" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "cyclicValueHelp" ((PVar "name") (PVar "ty")) (EIf (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EVar "ty")) (EVar "headTyconMono")) (EApp (EVar "Some") (EVar "parserHead"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a grammar that refers to itself is built with `recursive` of `parser`: write `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = recursive grammar`, and `grammar "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = ...` with the rules that refer to `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in its `where`"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "make it a function, `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " () = ...`, or move the recursive reference under a `defer` block or a lambda that initialisation does not call"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "orphanImplMsg" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "orphanImplMsg" ((PVar "iface") (PVar "head") (PVar "homes")) (EBlock (DoLet false false (PVar "named") (EIf (EApp (EVar "isEmptyL") (EVar "homes")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "quotedNames") (EVar "homes")))) (ELit (LString ")"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl of `")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` for `"))) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "` is an orphan: this module declares neither the interface nor a type in the head. Declare it in the module of `"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` or of one of the head's types"))) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ", or wrap the type in a local `data`"))))))
(DTypeSig true "helpText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "helpText" ((PLit (LString ""))) (EVar "None"))
(DFunDef false "helpText" ((PVar "help")) (EApp (EVar "Some") (EVar "help")))
(DTypeSig true "helpedKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "helpedKey" ((PVar "msg") (PCon "None")) (EVar "msg"))
(DFunDef false "helpedKey" ((PVar "msg") (PCon "Some" (PVar "help"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\t+help\t"))) (EApp (EVar "$core.display") (EVar "help"))) (ELit (LString ""))))
