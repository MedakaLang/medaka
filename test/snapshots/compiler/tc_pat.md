# META
source_lines=948
stages=DESUGAR,MARK
# SOURCE
-- tc_pat: pattern inference: literal, constructor, tuple, list, record and existential-opening
-- patterns, binder types, and the module-end settle of the deferred literal patterns
-- (`settleDeferredPatLits`).
--
-- Spec: HM-CORE has no section on pattern typing yet (owed, #2555); language-design Data Types;
-- EFFECTS section 4.1.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_infer_records`,
-- `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_term_env.{
  builtBy, extendLocalVars, lookupCtor, lookupHeadRecord
}
import types.tc_scheme.{
  freshAuthSubstOpening, freshAuthSubstOpeningIn, freshSubst, freshEffSubst,
  freshRecordRows
}
import types.tc_solve.{localSourceName}
import types.tc_diag_text.{
  boxedLitPatHelp, boxedLitPatMsg, existentialEscapeMsg, existentialScopeMsg,
  orTooManyMsg, patternArityMsg, unknownCtorMsg, unknownFieldMsg,
  unknownRecordMsg, repeatedPatFieldMsg, mismatchSides
}
import types.tc_unify.{bindFrom, unifyIn}
import types.tc_types.{
  DynCtx, dynFor, ExistentialScope(..), GraphCtx, ModuleCtx, TcEnv
}
import types.tc_diag.{
  erredDuring, pushTypeError, pushTypeErrorAt, recordOncePerBinding,
  recordTypeError, typeScopeHere
}
import types.tc_grants.{markSourceless}
import types.tc_unify_into.{operandSlot}
import types.tc_decl_envs.{RecordInfo(..)}
import types.tc_state.{dynAtIfSome, envAtIfSome}
import types.tc_mono.{
  authCellsIn, foldrFun, funArity, headsClash, litType, monoScheme, peelArrows,
  recordAuthCells, resultAfterArrows, spineArgs, substMono, tconBuiltin,
  tupleMono, tyvarId
}
import types.tc_held.{PendingBinder(..)}
import types.tc_bindings.{LocalBinder(..)}
import types.tc_vars.{enterLevel, freshVar, lowerToCurrent, raiseAuthvarLevel}
import types.tc_deferred.{exitLevel}
import support.diag_codes.{DiagCode(..)}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omLookup
}
import types.effect_authority.{
  Authority(..), Authvar(..), authvarId, authvarLevel, authvarName, closedLevel
}
import frontend.ast.{
  BinderId(..),
  Ident,
  LetBind(..),
  Lit(..),
  Loc(..),
  Ns(..),
  Pat(..),
  RecPatField(..),
  TyConOrigin,
  mkIdent,
  isBoxed64Head,
  isTaggedFixedHead,
  orCountProduct,
  orElseLoc,
  patLoc,
  writtenLoc,
}
import types.effect_bindings.{BindingSummary(..)}
import types.repr.{Mono(..), Scheme(..), VecObl, normalize, ppMono}
import types.publish.{Behind(..), Clash(..), TcDiag(..)}
import support.util.{
  allList, anyList, filterList, i64HalvesLiteral, listLen, lookupAssoc,
  reverseL, u64HalvesHex, zipL
}
import list.{filterMap, findMap}
import types.effect_rows.{Effvar}
import map as IdMap
import map.{Map}

-- `loc` is the BINDER's own source span (#2092) — `None` only where the binding
-- site genuinely has none to give.  Discarding it is what made the hover tier
-- order unfixable: without a position there is no way to tell a local that is
-- in scope at the cursor from one bound in an unrelated declaration.
-- [context] is the predicates the binder generalized over, over [v]'s variables.
export
recordLocalBind : ModuleCtx ->
  String ->
  Option Loc ->
  BinderId ->
  Mono ->
  List VecObl ->
  Unit
recordLocalBind mctx name loc bid v context =
  recordBinderType mctx.mcGraph bid name v None False
  recordHoverBinder mctx name loc v context

-- The binder's row alone, for one whose runtime type is queued apart.
export
recordHoverBinder : ModuleCtx ->
  String ->
  Option Loc ->
  Mono ->
  List VecObl ->
  Unit
recordHoverBinder mctx name loc v context =
  mctx.mcCells.localBindRefs :=
    LocalBinder {
        lbName = localSourceName name,
        lbLoc = loc,
        lbMono = v,
        lbContext = context,
      }
      :: mctx.mcCells.localBindRefs.value

-- Queue binder [bid]'s type for the runtime-type table.  [arity] is `Some n` for
-- a function binder, whose return type is read after its n declared parameters;
-- [signed] is whether that function has a declared type signature.
-- A binder no minting pass visited (a node the typechecker or a later pass
-- synthesized) has no id to publish under and is skipped.
export
recordBinderType : GraphCtx ->
  BinderId ->
  String ->
  Mono ->
  Option Int ->
  Bool ->
  Unit
recordBinderType gctx bid name v arity signed = match bid
  BinderId _ i =>
    if i < 0 then
      ()
    else
      let g = gctx.graphRun
      g.binderPending :=
        PendingBinder bid (localSourceName name) v arity signed
          :: g.binderPending.value

-- A constructor in PATTERN position: its universals freshen as at any use,
-- but an existential binder (§4.1) is OPENED — a fresh RIGID authority the
-- arm may relate values by and never solve — and parked for the pattern
-- site (`takePatLits`/`settlePatLits`), which decides whether it may open one.
instantiateCtorPattern : ModuleCtx -> Scheme -> Mono
instantiateCtorPattern mctx (Forall ids evars avars _ _ t) =
  let (asub, opened) = freshAuthSubstOpening mctx avars t
  openExistentials mctx opened
  substMono mctx.mcGraph (freshSubst mctx ids) (freshEffSubst mctx evars) asub t

openExistentials : ModuleCtx -> List (Ref Authvar) -> Unit
openExistentials _mctx [] = ()
openExistentials mctx cells =
  markSourceless mctx.mcGraph (map authvarId cells)
  mctx.mcCells.openedExistentialsRef :=
    cells ++ mctx.mcCells.openedExistentialsRef.value

-- ── a pattern meets the type of what it matches ───────────────────────────
-- [pat], whose own type is [own], takes a value of type [given].
export
bindPat : TcEnv -> Pat -> Mono -> Mono -> Unit
bindPat env pat own given =
  let dyn =
    if patIsFlat pat && not (headsClash own given) then
      env.teDyn
    else
      meetingAt env env.teDyn pat given
  bindFrom dyn own given

-- Whether [pat] tests no more than its own head, whose type is then the only one
-- that can clash.
patIsFlat : Pat -> Bool
patIsFlat (PLoc _ p) = patIsFlat p
patIsFlat (PCon _ _ ps | PTuple ps | PList ps) = allList patBindsAny ps
patIsFlat (PCons h t) = patBindsAny h && patBindsAny t
patIsFlat (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = True
patIsFlat (PAs _ _ _ _ | PRec _ _ _ _ | PAnn _ _ | POr _) = False

-- The context in which the constructor of type [ctorType], written at [at], is
-- applied to [pats].
meetingFields : TcEnv -> Option Loc -> List Pat -> Mono -> DynCtx
meetingFields env at pats ctorType
  | allList patBindsAny pats = env.teDyn
  | otherwise =
    let place a b =
      let fields = peelArrows (listLen pats) ctorType
      orElseLoc (placeOfClash a b (clashesIn env pats fields)) at
    { env.teDyn | dcBlame = Some place }

-- The parameters [pats], of types [owns], take values of types [given], for the
-- prefix all three lists cover.  The answer is the types they are taken at: a
-- parameter whose pattern does not fit its type is reported there and is read as
-- the type it was given.
export
bindParams : TcEnv -> List Pat -> List Mono -> List Mono -> List Mono
bindParams env pats owns0 wants0
  | allList patBindsAny pats =
    bindEach owns0 wants0
    owns0
  | otherwise = go pats owns0 wants0
  where
    bindEach (own :: owns) (want :: wants) =
      bindFrom env.teDyn own want
      bindEach owns wants
    bindEach _ _ = ()
    go (p :: ps) (own :: owns) (want :: wants) =
      let (erred, _) =
        erredDuring env.teDyn.dcModule (_ => bindPat env p own want)
      (if erred then want else own) :: go ps owns wants
    go _ owns _ = owns

-- [dyn] while [pat] is equated with [given]: a mismatch is placed at the part of
-- the pattern it comes from, or at the whole of it.
export
meetingAt : TcEnv -> DynCtx -> Pat -> Mono -> DynCtx
meetingAt env dyn pat given
  | patBindsAny pat = dyn
  | otherwise =
    let place a b =
      orElseLoc (placeOfClash a b (patClashes env None pat given)) (patLoc pat)
    { dyn | dcBlame = Some place }

patBindsAny : Pat -> Bool
patBindsAny (PVar _ _ _ | PWild | PLoc _ PWild) = True
patBindsAny _ = False

-- A part of a pattern that no value of the type expected there matches: its place,
-- the type it has and the type expected.
data PatClash = PatClash (Option Loc) Mono Mono

-- The clash that unification met as [a] against [b].
placeOfClash : Mono -> Mono -> List PatClash -> Option Loc
placeOfClash a b clashes = flatMap clashPlace (find met clashes)
  where
    clashPlace (PatClash loc _ _) = loc
    met (PatClash _ own want) =
      alike own a && alike want b || alike own b && alike want a
    alike x y = not (headsClash x y)

-- The clashes of [pat], written at [at] when it has no place, with the type [want],
-- outermost first.  Only a report asks, so inference keeps no sub-pattern's type.  An
-- integer literal has none: its type is settled apart (`settlePatLits`).
patClashes : TcEnv -> Option Loc -> Pat -> Mono -> List PatClash
patClashes env place pat want = go place pat
  where
    go _ (PLoc loc p) = go (Some loc) p
    go at (PAs _ _ _ p | PAnn p _) = go at p
    go at (POr ps) = flatMap (go at) ps
    go _ (PLit (LInt _) | PRng (LInt _) _ _ | PVar _ _ _ | PWild) = []
    go at (PLit l | PRng l _ _) = clashOr at (litType l) want (_ => [])
    go at (PTuple ps) =
      clashOr at (tupleMono (map (_ => anyMono env) ps)) want (clashesIn env ps)
    go at (PList ps) = clashOr at (listOf (anyMono env)) want (args =>
      flatMap (p => clashesIn env [p] args) ps)
    go at (PCons h t) = clashOr at (listOf (anyMono env)) want (args =>
      clashesIn env [h] args ++ go None t)
    go at (PCon name org ps) = match lookupCtor env org name
      None => []
      Some (Forall _ _ _ _ _ t) =>
        let result = optionOr t (resultAfterArrows (funArity t) t)
        clashOr at result want (args =>
          let params = peelArrows (funArity t) t
          clashesIn env ps (map (typeAt env result args) params))
    go at (PRec name org fields _) =
      match lookupHeadRecord env.teDyn.dcModule name org
        None => []
        Some (RecordInfo _ _ result types _) => clashOr at result want (args =>
          flatMap
            (fieldClashes env (label =>
              map (typeAt env result args) (lookupAssoc label types)))
            fields)

fieldClashes : TcEnv -> (String -> Option Mono) -> RecPatField -> List PatClash
fieldClashes env typeOf (RecPatField label loc _ (Some p)) = match typeOf label
  Some want => patClashes env (writtenLoc loc) p want
  None => []
fieldClashes _ _ (RecPatField _ _ _ None) = []

-- A clash of the heads, or those [inside] finds given the arguments of [want]'s head.
clashOr : Option Loc ->
  Mono ->
  Mono ->
  (List Mono -> List PatClash) ->
  List PatClash
clashOr at own want inside
  | headsClash own want = [PatClash at own want]
  | otherwise = inside (spineArgs want)

clashesIn : TcEnv -> List Pat -> List Mono -> List PatClash
clashesIn env ps wants =
  flatMap ((p, want) => patClashes env None p want) (zipL ps wants)

-- [t], written over the variables that [result]'s head is applied to, at [args].
typeAt : TcEnv -> Mono -> List Mono -> Mono -> Mono
typeAt env result args t =
  substMono
    env.teDyn.dcModule.mcGraph
    (filterMap
      ((v, arg) => match normalize v
        TVar cell => Some (tyvarId cell, arg)
        _ => None)
      (zipL (spineArgs result) args))
    []
    []
    t

anyMono : TcEnv -> Mono
anyMono env = freshVar env.teDyn.dcModule ()

listOf : Mono -> Mono
listOf t = TApp (tconBuiltin "List") t

-- ── pattern inference: returns the pattern's type + the bindings it adds ───
-- The entry points for a pattern context: a clause's parameters, an arm's
-- pattern, a let or guard pattern.  Lowering expands the whole context's
-- or-patterns into their product of candidates, so the cap is checked here, once
-- per context, and recursion goes through `inferPatNode`.
export
inferPat : TcEnv -> Pat -> (Mono, List (String, Scheme))
inferPat env p =
  checkOrCandidateCap env [p]
  inferPatNode env p

export
inferPats : TcEnv -> List Pat -> (List Mono, List (String, Scheme))
inferPats env ps =
  checkOrCandidateCap env ps
  inferPatsNode env ps

checkOrCandidateCap : TcEnv -> List Pat -> Unit
checkOrCandidateCap env ps =
  let n = orCountProduct ps
  if n > orCandidateCap then
    pushTypeErrorAt
      env.teDyn.dcModule
      TOrPatternTooMany
      (orElseLoc (findMap patLoc ps) env.teDyn.dcModule.mcLoc)
      (orTooManyMsg n orCandidateCap)

orCandidateCap : Int
orCandidateCap = 256

inferPatNode : TcEnv -> Pat -> (Mono, List (String, Scheme))
inferPatNode env (PLoc loc p) = inferPatAt env (Some loc) p
inferPatNode env p = inferPatAt env None p

-- [at] is where the source writes the pattern, when it says; an error about the
-- pattern's own form is placed there, or at the construct around it.
inferPatAt : TcEnv -> Option Loc -> Pat -> (Mono, List (String, Scheme))
inferPatAt env _ (PVar x xloc bid) =
  let v = freshVar env.teDyn.dcModule ()
  recordLocalBind env.teDyn.dcModule x (Some xloc) bid v []
  (v, [(x, monoScheme v)])
inferPatAt env _ PWild = (freshVar env.teDyn.dcModule (), [])
inferPatAt env at (PLit (LInt n)) = inferIntLitPat env.teDyn.dcModule at n
inferPatAt env at (PLit (LU64 hi lo)) =
  inferU64LitPat env.teDyn.dcModule at hi lo
inferPatAt env at (PLit (LI64 hi lo)) =
  refuseBoxedLitPat env.teDyn.dcModule "I64" (i64HalvesLiteral hi lo) at
  (tconBuiltin "I64", [])
inferPatAt _env _ (PLit l) = (litType l, [])
inferPatAt env at (PCon name org pats) = inferPatCon env at name org pats
inferPatAt env _ (PTuple pats) = inferPatTuple env pats
inferPatAt env _ (PCons h t) = inferPatCons env h t
inferPatAt env _ (PList pats) = inferPatList env pats
inferPatAt env _ (PAs x xloc bid p) = inferPatAs env x xloc bid p
inferPatAt env at (PRec name org fields _) = inferPatRec env at name org fields
inferPatAt env at (PRng lo hi _) = inferPatRng env.teDyn.dcModule at lo hi
inferPatAt env _ (POr alts) = inferOrPat env alts
inferPatAt env _ (PLoc loc p) = inferPatAt env (Some loc) p
inferPatAt _env _ (PAnn _ _) = panic "typecheck: unsupported pattern"

-- An or-pattern matches the scrutinee through any alternative, so every alternative has
-- the scrutinee's type and binds each name at one type.  A binder holds the value of
-- whichever alternative matched, so its type is the slot every alternative's binder of
-- that name flows into (`operandSlot`): a qualifier survives only as the join of theirs.
-- A name binds one BinderId across alternatives (desugar.stampPat), so every alternative's
-- site records under that id.
inferOrPat : TcEnv -> List Pat -> (Mono, List (String, Scheme))
inferOrPat env [] = (freshVar env.teDyn.dcModule (), [])
inferOrPat env (first :: rest) =
  let fr = inferPatNode env first
  (fst fr, inferOrAlts env fr 2 rest)

-- The binders of the or-pattern whose first alternative is [fr].
inferOrAlts : TcEnv ->
  (Mono, List (String, Scheme)) ->
  Int ->
  List Pat ->
  List (String, Scheme)
inferOrAlts env (scrutTy, binds0) k0 alts0 = go k0 binds0 alts0
  where
    go _ binds [] = binds
    go k binds (alt :: rest) =
      let ar = inferPatNode env alt
      unifyIn (meetingAt env env.teDyn alt scrutTy) scrutTy (fst ar)
      let at = envAtIfSome (patLoc alt) env
      go (k + 1) (map (joinOrBinder at k (snd ar)) binds) rest

-- The mismatch is also reported by unification itself; this adds the diagnostic that
-- names the two alternatives, which unification cannot.
joinOrBinder : TcEnv ->
  Int ->
  List (String, Scheme) ->
  (String, Scheme) ->
  (String, Scheme)
joinOrBinder env k binds (name, scheme@(Forall _ _ _ _ _ t1)) =
  match lookupAssoc name binds
    None => (name, scheme)
    Some (Forall _ _ _ _ _ t2) =>
      let (erred, slot) =
        erredDuring env.teDyn.dcModule (_ => operandSlot env.teDyn t1 t2)
      if erred then
        let (first, other) =
          mismatchSides
            (typeScopeHere env.teDyn.dcModule)
            (normalize t1)
            (normalize t2)
        pushTypeError
          env.teDyn.dcModule
          TOrPatternBinderTypes
          "the alternatives of an or-pattern must bind `\{name}` at one type, but alternative 1 binds it as \{first} and alternative \{intToString k} as \{other}"
      (name, monoScheme slot)

-- range pattern `lo..hi` / `lo..=hi`: Int, Char, byte and fixed-width bounds
-- are valid; binds no variables.  Integer bounds are typed by the scrutinee
-- exactly as integer literal patterns are (`inferIntLitPat`), one parked
-- literal per bound, so both are range-checked against a fixed-width head.
inferPatRng : ModuleCtx ->
  Option Loc ->
  Lit ->
  Lit ->
  (Mono, List (String, Scheme))
inferPatRng mctx at (LInt lo) (LInt hi) =
  let a = freshVar mctx ()
  parkIntLit mctx at a lo
  parkIntLit mctx at a hi
  (a, [])
inferPatRng _mctx _ (LByte _) (LByte _) = (tconBuiltin "U8", [])
inferPatRng _mctx _ (LChar _) (LChar _) = (tconBuiltin "Char", [])
inferPatRng mctx at lo hi =
  recordOncePerBinding
    mctx
    (TcDiag
      TTypeMismatch
      1
      (orElseLoc at mctx.mcLoc)
      "type mismatch: \{ppMono (litType lo)} vs \{ppMono (litType hi)}"
      None
      None
      (TcClash (Mismatched (litType lo) (litType hi) None)))
  (tconBuiltin "Int", [])

inferPatRec : TcEnv ->
  Option Loc ->
  String ->
  TyConOrigin ->
  List RecPatField ->
  (Mono, List (String, Scheme))
inferPatRec env at name org fields =
  match lookupHeadRecord env.teDyn.dcModule name org
    None =>
      pushTypeErrorAt
        env.teDyn.dcModule
        TUnknownRecord
        (orElseLoc at env.teDyn.dcModule.mcLoc)
        (unknownRecordMsg name)
      (freshVar env.teDyn.dcModule (), bindRecPatFieldsFresh env fields)
    -- A field whose label has no place is reported at the record's name.
    Some ri => inferPatRecWith (envAtIfSome at env) name ri fields

-- bind a record pattern's fields against fresh types, NO unknown-field check
-- (the record itself is already-reported unknown; see inferPatRec error path)
bindRecPatFieldsFresh : TcEnv -> List RecPatField -> List (String, Scheme)
bindRecPatFieldsFresh env fields =
  flatMap
    (field => inferRecPatFieldWith env (freshVar env.teDyn.dcModule ()) field)
    fields

inferPatRecWith : TcEnv ->
  String ->
  RecordInfo ->
  List RecPatField ->
  (Mono, List (String, Scheme))
inferPatRecWith env rname ri fields =
  let (ir, opened) = instantiateRecordOpening env.teDyn.dcModule ri
  openExistentials env.teDyn.dcModule opened
  (fst ir, inferRecPatFields env rname (snd ir) fields)

inferRecPatFields : TcEnv ->
  String ->
  List (String, Mono) ->
  List RecPatField ->
  List (String, Scheme)
inferRecPatFields env rname fieldTypes xs0 = go omEmpty xs0
  where
    written = omFromNames (map ((RecPatField f _ _ _) => f) xs0) omEmpty
    types =
      omFromPairs
        (reverseL (filterList (ft => omHasKey (fst ft) written) fieldTypes))
        omEmpty
    go _ [] = []
    go seen ((field@(RecPatField fname loc _ _)) :: rest) =
      if omHasKey fname seen then
        pushTypeErrorAt
          env.teDyn.dcModule
          TRepeatedField
          (orElseLoc (writtenLoc loc) env.teDyn.dcModule.mcLoc)
          (repeatedPatFieldMsg fname rname)
      inferRecPatField env rname types field ++ go (omInsert fname () seen) rest

inferRecPatField : TcEnv ->
  String ->
  OrdMap Mono ->
  RecPatField ->
  List (String, Scheme)
inferRecPatField env rname fieldTypes (field@(RecPatField fname loc _ _)) =
  match omLookup fname fieldTypes
    None =>
      pushTypeErrorAt
        env.teDyn.dcModule
        TUnknownField
        (orElseLoc (writtenLoc loc) env.teDyn.dcModule.mcLoc)
        (unknownFieldMsg fname rname)
      inferRecPatFieldWith env (freshVar env.teDyn.dcModule ()) field
    Some ft => inferRecPatFieldWith env ft field

-- A pun binds the field's own type, at the label's place.
inferRecPatFieldWith : TcEnv -> Mono -> RecPatField -> List (String, Scheme)
inferRecPatFieldWith env ft (RecPatField fname loc bid None) =
  recordLocalBind env.teDyn.dcModule fname (Some loc) bid ft []
  [(fname, monoScheme ft)]
inferRecPatFieldWith env ft (RecPatField _ _ _ (Some p)) =
  let pr = inferPatNode env p
  bindPat env p (fst pr) ft
  snd pr

-- INTEGER-TYPES-DESIGN §3.2 item 5: an integer literal PATTERN takes its type from
-- the scrutinee when that is a builtin integer head, and is `Int` otherwise.  It is
-- inferred as a fresh var and parked on `patLitPending`; the pattern site that
-- unifies the pattern with its scrutinee (or a signature's domain) then settles it
-- with `settlePatLits`, or defers it to `generalize` when the scrutinee's type is
-- not known yet.  Either way the var is settled before anything can quantify it,
-- so a literal pattern never makes a binding polymorphic.
inferIntLitPat : ModuleCtx -> Option Loc -> Int -> (Mono, List (String, Scheme))
inferIntLitPat mctx at n =
  let a = freshVar mctx ()
  parkIntLit mctx at a n
  (a, [])

parkIntLit : ModuleCtx -> Option Loc -> Mono -> Int -> Unit
parkIntLit mctx at a n =
  mctx.mcCells.patLitPending :=
    (a, n, orElseLoc at mctx.mcLoc) :: mctx.mcCells.patLitPending.value

-- Open a pattern site: park the literals of any enclosing site and start
-- empty.  The existentials a pattern opens are parked the same way; a match
-- arm or a clause takes them (`takeOpenedExistentials`) before settling, every
-- other site finds them still parked at `settlePatLits` and refuses them,
-- since only an arm or a clause has a scope to close them in.
export
takePatLits : ModuleCtx -> Unit -> List (Mono, Int, Option Loc)
takePatLits mctx _ =
  parkOpenedExistentials mctx ()
  let saved = mctx.mcCells.patLitPending.value
  mctx.mcCells.patLitPending := []
  saved

-- Close a pattern site, after its pattern met its scrutinee.  A literal whose var
-- is now a fixed-width head keeps that type and joins the literal range check; one
-- whose var is any other type is `Int`, exactly as a literal pattern always was (a
-- non-integer scrutinee is the same `Int vs T` mismatch).  A var still unknown here
-- (a lambda's parameter, typed only by a later argument) is deferred: `generalize`
-- defaults it to `Int` before it could be quantified, and the module's end settles
-- whatever remains (`settleDeferredPatLits`).  [at] is where the site's pattern is
-- written, for an existential it may not open.
export
settlePatLits : DynCtx -> Option Loc -> List (Mono, Int, Option Loc) -> Unit
settlePatLits dyn at saved =
  refuseOpenedExistentials dyn.dcModule at
  settlePatLitsOnly dyn saved

parkOpenedExistentials : ModuleCtx -> Unit -> Unit
parkOpenedExistentials mctx _ =
  mctx.mcCells.openedExistentialsStackRef :=
    mctx.mcCells.openedExistentialsRef.value
      :: mctx.mcCells.openedExistentialsStackRef.value
  mctx.mcCells.openedExistentialsRef := []

-- The existentials the current pattern site opened, handed to the site that
-- may close them; the site's accumulator is left empty for `settlePatLits`.
export
takeOpenedExistentials : ModuleCtx -> Unit -> List (Ref Authvar)
takeOpenedExistentials mctx _ =
  let opened = mctx.mcCells.openedExistentialsRef.value
  mctx.mcCells.openedExistentialsRef := []
  opened

refuseOpenedExistentials : ModuleCtx -> Option Loc -> Unit
refuseOpenedExistentials mctx at =
  let opened = mctx.mcCells.openedExistentialsRef.value
  match opened
    [] => ()
    cell :: _ =>
      pushTypeErrorAt
        mctx
        TAuthorityExistentialScope
        (orElseLoc at mctx.mcLoc)
        (existentialScopeMsg (authvarName cell))
  match mctx.mcCells.openedExistentialsStackRef.value
    outer :: rest =>
      mctx.mcCells.openedExistentialsRef := outer
      mctx.mcCells.openedExistentialsStackRef := rest
    [] => mctx.mcCells.openedExistentialsRef := []

settlePatLitsOnly : DynCtx -> List (Mono, Int, Option Loc) -> Unit
settlePatLitsOnly dyn saved =
  settlePatLitsGo dyn False dyn.dcModule.mcCells.patLitPending.value
  dyn.dcModule.mcCells.patLitPending := saved

-- [final]: the module is done, so an unknown var defaults instead of deferring.
-- A literal that does not fit is a mismatch of the pattern, never of the monad of the
-- do-chain it stands in.
settlePatLitsGo : DynCtx -> Bool -> List (Mono, Int, Option Loc) -> Unit
settlePatLitsGo dyn final xs0 = go xs0
  where
    here loc = dynAtIfSome loc { dyn | dcDo = None }
    go [] = ()
    go ((a, n, loc) :: rest) =
      match normalize a
        TCon tag _ if isTaggedFixedHead tag =>
          dyn.dcModule.mcCells.numlitRanges :=
            (a, n, loc) :: dyn.dcModule.mcCells.numlitRanges.value
        TCon tag _ if isBoxed64Head tag =>
          refuseBoxedLitPat dyn.dcModule tag (intToString n) loc
        TVar _ =>
          if final then
            unifyIn (here loc) (tconBuiltin "Int") a
          else
            dyn.dcModule.mcCells.patLitDeferred :=
              (a, n, loc) :: dyn.dcModule.mcCells.patLitDeferred.value
            dyn.dcModule.mcCells.patLitOpen :=
              a :: dyn.dcModule.mcCells.patLitOpen.value
        _ => unifyIn (here loc) (tconBuiltin "Int") a
      go rest

-- The module's inference is complete: every deferred literal pattern takes the
-- type its scrutinee finally got, or `Int`.
export
settleDeferredPatLits : ModuleCtx -> Unit -> Unit
settleDeferredPatLits mctx _ =
  let deferred = mctx.mcCells.patLitDeferred.value
  mctx.mcCells.patLitDeferred := []
  mctx.mcCells.patLitOpen := []
  settlePatLitsGo (dynFor mctx) True deferred

-- A `U64` or `I64` is a boxed cell, and no engine's pattern matcher compares one
-- against a constant, so a literal pattern cannot match it (INTEGER-TYPES-DESIGN
-- §3.2 item 5 builds the tagged heads only).  Refused, never compiled to an arm
-- that silently never matches: an ordinary literal whose scrutinee grounded to
-- `U64` or `I64` (`settlePatLitsGo`), and a wide one wherever it is written
-- (`exprToPat` keeps it as `LU64`).
refuseBoxedLitPat : ModuleCtx -> String -> String -> Option Loc -> Unit
refuseBoxedLitPat mctx tag lit loc =
  recordTypeError
    mctx
    (TcDiag
      TTypeMismatch
      1
      (orElseLoc loc mctx.mcLoc)
      (boxedLitPatMsg tag lit)
      (Some (boxedLitPatHelp lit))
      None
      TcAlone)

inferU64LitPat : ModuleCtx ->
  Option Loc ->
  Int ->
  Int ->
  (Mono, List (String, Scheme))
inferU64LitPat mctx at hi lo =
  refuseBoxedLitPat mctx "U64" ("0x" ++ u64HalvesHex hi lo) at
  (tconBuiltin "U64", [])

inferPatCon : TcEnv ->
  Option Loc ->
  String ->
  TyConOrigin ->
  List Pat ->
  (Mono, List (String, Scheme))
inferPatCon env at name org pats = match lookupCtor env org name
  None =>
    pushTypeErrorAt
      env.teDyn.dcModule
      TUnknownCtor
      (orElseLoc at env.teDyn.dcModule.mcLoc)
      (unknownCtorMsg name)
    let pr = inferPatsNode env pats
    (freshVar env.teDyn.dcModule (), snd pr)
  Some scheme => inferPatConWith env at name scheme pats

-- The count is checked before the types: a pattern short of arguments would
-- otherwise have the type of the partly applied constructor and match a function.
inferPatConWith : TcEnv ->
  Option Loc ->
  String ->
  Scheme ->
  List Pat ->
  (Mono, List (String, Scheme))
inferPatConWith env at name scheme pats =
  let mctx = env.teDyn.dcModule
  let ctorType = instantiateCtorPattern mctx scheme
  let pr = inferPatsNode env pats
  let (takes, got) = (funArity ctorType, length pats)
  if takes /= got then
    pushTypeErrorAt
      mctx
      TPatternArity
      (orElseLoc at mctx.mcLoc)
      (patternArityMsg name takes got)
    (freshVar mctx (), snd pr)
  else
    let resultVar = freshVar mctx ()
    unifyIn
      (meetingFields env at pats ctorType)
      ctorType
      (foldrFun (fst pr) resultVar)
    (resultVar, snd pr)

inferPatsNode : TcEnv -> List Pat -> (List Mono, List (String, Scheme))
inferPatsNode _env [] = ([], [])
inferPatsNode env (p :: ps) =
  let pr = inferPatNode env p
  let rest = inferPatsNode env ps
  (fst pr :: fst rest, snd pr ++ snd rest)

inferPatTuple : TcEnv -> List Pat -> (Mono, List (String, Scheme))
inferPatTuple env pats =
  let pr = inferPatsNode env pats
  (tupleMono (fst pr), snd pr)

inferPatCons : TcEnv -> Pat -> Pat -> (Mono, List (String, Scheme))
inferPatCons env h t =
  let hr = inferPatNode env h
  let tr = inferPatNode env t
  let listTy = listOf (fst hr)
  unifyIn (meetingAt env env.teDyn t listTy) (fst tr) listTy
  (listTy, snd hr ++ snd tr)

inferPatList : TcEnv -> List Pat -> (Mono, List (String, Scheme))
inferPatList env pats =
  let elem = freshVar env.teDyn.dcModule ()
  let pr = inferPatsNode env pats
  each
    ((p, t) => unifyIn (meetingAt env env.teDyn p elem) elem t)
    (zipL pats (fst pr))
  (listOf elem, snd pr)

inferPatAs : TcEnv ->
  String ->
  Loc ->
  BinderId ->
  Pat ->
  (Mono, List (String, Scheme))
inferPatAs env x xloc bid p =
  let pr = inferPatNode env p
  recordLocalBind env.teDyn.dcModule x (Some xloc) bid (fst pr) []
  (fst pr, (x, monoScheme (fst pr)) :: snd pr)

-- [env] with the names of [pats] bound to [binders].  A name an as-pattern
-- binds over one constructor's pattern (`x@(C ..)`) is known to hold a value
-- that constructor built; no other binding of a name is.
export
extendPatVars : TcEnv -> List Pat -> List (String, Scheme) -> TcEnv
extendPatVars env pats binders =
  fold builtBy (extendLocalVars env binders) (ctorBoundAll pats [])

ctorBoundAll : List Pat -> List CtorBound -> List CtorBound
ctorBoundAll [] acc = acc
ctorBoundAll (p :: rest) acc = ctorBoundOnto p (ctorBoundAll rest acc)

-- A name, the as-pattern binder that binds it, and the constructor of the
-- pattern that binder is over.
type CtorBound = (String, (BinderId, Ident))

-- The names of [p] an as-pattern binds over one constructor's pattern, onto
-- [acc].  An or-pattern keeps a name its alternatives all bind over the same
-- constructor, under the first alternative's binder, which is the one an
-- occurrence of the name is resolved to.
ctorBoundOnto : Pat -> List CtorBound -> List CtorBound
ctorBoundOnto (PAs x _ binder p) acc = match headCtor p
  Some ctor => (x, (binder, ctor)) :: ctorBoundOnto p acc
  None => ctorBoundOnto p acc
ctorBoundOnto (PCon _ _ ps | PTuple ps | PList ps) acc = ctorBoundAll ps acc
ctorBoundOnto (PCons h t) acc = ctorBoundOnto h (ctorBoundOnto t acc)
ctorBoundOnto (PRec _ _ fields _) acc = ctorBoundFields fields acc
ctorBoundOnto (POr []) acc = acc
ctorBoundOnto (POr (p :: rest)) acc =
  let others = map (alt => ctorBoundOnto alt []) rest
  let same x ctor (y, (_, other)) = x == y && ctor == other
  let agreed (x, (_, ctor)) = allList (anyList (same x ctor)) others
  filterList agreed (ctorBoundOnto p []) ++ acc
ctorBoundOnto (PAnn p _ | PLoc _ p) acc = ctorBoundOnto p acc
ctorBoundOnto (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) acc = acc

ctorBoundFields : List RecPatField -> List CtorBound -> List CtorBound
ctorBoundFields [] acc = acc
ctorBoundFields ((RecPatField _ _ _ (Some p)) :: rest) acc =
  ctorBoundOnto p (ctorBoundFields rest acc)
ctorBoundFields ((RecPatField _ _ _ None) :: rest) acc =
  ctorBoundFields rest acc

-- The one constructor that built every value [p] matches, where [p] names it.
headCtor : Pat -> Option Ident
headCtor (PCon name origin _ | PRec name origin _ _) =
  mkIdent NsCtor origin name
headCtor (PAs _ _ _ p | PAnn p _ | PLoc _ p) = headCtor p
headCtor (POr (p :: rest)) = match headCtor p
  Some ctor if allList (alt => headCtor alt == Some ctor) rest => Some ctor
  _ => None
headCtor (PVar _ _ _ | PWild | PLit _ | PRng _ _ _ | POr []) = None
headCtor (PCons _ _ | PTuple _ | PList _) = None

-- Does the pattern name a constructor with an existential binder?  Decided
-- before inference so the arm can enter its level first.
export
patOpensExistentials : TcEnv -> Pat -> Bool
patOpensExistentials env (PCon name org pats) =
  ctorHasExistentials env.teDyn.dcModule.mcGraph (lookupCtor env org name)
    || anyList (patOpensExistentials env) pats
patOpensExistentials env (PRec name org fields _) =
  recordHasExistentials
      env.teDyn.dcModule.mcGraph
      (lookupHeadRecord env.teDyn.dcModule name org)
    || anyList (recPatFieldOpens env) fields
patOpensExistentials env (PTuple pats) = anyList (patOpensExistentials env) pats
patOpensExistentials env (PList pats) = anyList (patOpensExistentials env) pats
patOpensExistentials env (PCons h t) =
  patOpensExistentials env h || patOpensExistentials env t
patOpensExistentials env (PAs _ _ _ p) = patOpensExistentials env p
patOpensExistentials env (POr alts) = anyList (patOpensExistentials env) alts
patOpensExistentials env (PAnn p _ | PLoc _ p) = patOpensExistentials env p
patOpensExistentials _env (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = False

recPatFieldOpens : TcEnv -> RecPatField -> Bool
recPatFieldOpens env (RecPatField _ _ _ (Some p)) = patOpensExistentials env p
recPatFieldOpens _env _ = False

ctorHasExistentials : GraphCtx -> Option Scheme -> Bool
ctorHasExistentials gctx (Some (Forall _ _ avars _ _ _)) =
  anyExistential gctx avars
ctorHasExistentials _gctx None = False

recordHasExistentials : GraphCtx -> Option RecordInfo -> Bool
recordHasExistentials gctx (Some (RecordInfo _ authIds _ _ _)) =
  anyExistential gctx authIds
recordHasExistentials _gctx None = False

anyExistential : GraphCtx -> List Int -> Bool
anyExistential gctx ids =
  anyList (id => IdMap.has id gctx.graphRun.ctorExistentialsRef.value) ids

export
openExistentialScope : ModuleCtx -> List (Ref Authvar) -> ExistentialScope
openExistentialScope _mctx [] = ExistentialScope [] 0
openExistentialScope mctx opened =
  enterLevel mctx ()
  let level = mctx.mcCells.currentLevel.value
  each (raiseAuthvarLevel level) opened
  ExistentialScope opened level

-- A cell in the scope's value, or lowered below the scope's level, escaped
-- (`T-AUTHORITY-ESCAPE`): the value cannot carry an authority nothing outside
-- the scope can name.  The variables of the value leave with it, so a row the value's
-- type leaves to inference is as old as the scope's use, and its solution names the
-- authority as the domain's top (`widenOpenedFor`).  A row the scope performed at the
-- authority is checked against the enclosing declaration as any row is (rigid: only the
-- label bare admits it), and an inferred row publishes it as the domain's top
-- (`defaultSourcelessAuthorities`).  A cell that did not escape is closed: a
-- goal of the arm decided after it ends still binds no older variable to a term that
-- holds it (`loweredLevel`).
export
closeExistentialScope : ModuleCtx ->
  ExistentialScope ->
  Mono ->
  Option Loc ->
  Unit
closeExistentialScope _mctx (ExistentialScope [] _) _ _ = ()
closeExistentialScope mctx (ExistentialScope opened level) t loc =
  exitLevel mctx ()
  let inValue = authCellsIn t Map.empty
  each
    (cell =>
      if IdMap.has (authvarId cell) inValue || authvarLevel cell < level then
        mctx.mcCells.escapedExistentialsRef :=
          IdMap.insert
            (authvarId cell)
            ()
            mctx.mcCells.escapedExistentialsRef.value
        pushTypeErrorAt
          mctx
          TAuthorityEscape
          loc
          (existentialEscapeMsg (authvarName cell))
      else
        raiseAuthvarLevel (closedLevel level) cell)
    opened
  if not (anyList (cell => IdMap.has (authvarId cell) inValue) opened) then
    lowerToCurrent mctx t

-- A record's params and authorities freshened together; the constructor's
-- existentials are OPENED (rigid cells, parked at the pattern site) rather
-- than freshened flexible — the record-pattern twin of `instantiateCtorPattern`.
-- A record CREATE goes through `instantiateRecordPacking`, which freshens every
-- authority flexible, since packing takes the value's own index.
instantiateRecordOpening : ModuleCtx ->
  RecordInfo ->
  ((Mono, List (String, Mono)), List (Ref Authvar))
instantiateRecordOpening mctx (RecordInfo paramIds authIds result fields _) =
  let subst = freshSubst mctx paramIds
  let esub = freshRecordRows mctx result
  let (asub, opened) =
    freshAuthSubstOpeningIn mctx authIds (recordAuthCells authIds result fields)
  (
    (
      substMono mctx.mcGraph subst esub asub result,
      map (substField mctx.mcGraph subst esub asub) fields,
    ),
    opened,
  )

substField : GraphCtx ->
  List (Int, Mono) ->
  List (Int, Ref Effvar) ->
  List (Int, Authority) ->
  (String, Mono) ->
  (String, Mono)
substField gctx subst esub asub (fn, fm) =
  (fn, substMono gctx subst esub asub fm)

-- A where/let group member's own type cell, the one its clauses are inferred
-- into, published with the member's declared parameter count.  A member is never
-- signed: a `LetBind` carries no type signature.
export
recordLetBindType : GraphCtx -> (LetBind, (String, BindingSummary)) -> Unit
recordLetBindType gctx (LetBind name _ _ bid, (_, summary)) =
  recordBinderType gctx bid name summary.bsValue (Some summary.bsArity) False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "builtBy" false) (mem "extendLocalVars" false) (mem "lookupCtor" false) (mem "lookupHeadRecord" false))))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "freshAuthSubstOpening" false) (mem "freshAuthSubstOpeningIn" false) (mem "freshSubst" false) (mem "freshEffSubst" false) (mem "freshRecordRows" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "localSourceName" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "boxedLitPatHelp" false) (mem "boxedLitPatMsg" false) (mem "existentialEscapeMsg" false) (mem "existentialScopeMsg" false) (mem "orTooManyMsg" false) (mem "patternArityMsg" false) (mem "unknownCtorMsg" false) (mem "unknownFieldMsg" false) (mem "unknownRecordMsg" false) (mem "repeatedPatFieldMsg" false) (mem "mismatchSides" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindFrom" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" false) (mem "dynFor" false) (mem "ExistentialScope" true) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "TcEnv" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "recordOncePerBinding" false) (mem "recordTypeError" false) (mem "typeScopeHere" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "markSourceless" false))))
(DUse false (UseGroup ("types" "tc_unify_into") ((mem "operandSlot" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "RecordInfo" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "envAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "foldrFun" false) (mem "funArity" false) (mem "headsClash" false) (mem "litType" false) (mem "monoScheme" false) (mem "peelArrows" false) (mem "recordAuthCells" false) (mem "resultAfterArrows" false) (mem "spineArgs" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tupleMono" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "PendingBinder" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "LocalBinder" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "enterLevel" false) (mem "freshVar" false) (mem "lowerToCurrent" false) (mem "raiseAuthvarLevel" false))))
(DUse false (UseGroup ("types" "tc_deferred") ((mem "exitLevel" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authvarId" false) (mem "authvarLevel" false) (mem "authvarName" false) (mem "closedLevel" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Ident" false) (mem "LetBind" true) (mem "Lit" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "RecPatField" true) (mem "TyConOrigin" false) (mem "mkIdent" false) (mem "isBoxed64Head" false) (mem "isTaggedFixedHead" false) (mem "orCountProduct" false) (mem "orElseLoc" false) (mem "patLoc" false) (mem "writtenLoc" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "VecObl" false) (mem "normalize" false) (mem "ppMono" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "i64HalvesLiteral" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "u64HalvesHex" false) (mem "zipL" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "findMap" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Effvar" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DTypeSig true "recordLocalBind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit"))))))))
(DFunDef false "recordLocalBind" ((PVar "mctx") (PVar "name") (PVar "loc") (PVar "bid") (PVar "v") (PVar "context")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordBinderType") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "bid")) (EVar "name")) (EVar "v")) (EVar "None")) (EVar "False"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordHoverBinder") (EVar "mctx")) (EVar "name")) (EVar "loc")) (EVar "v")) (EVar "context")))))
(DTypeSig true "recordHoverBinder" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit")))))))
(DFunDef false "recordHoverBinder" ((PVar "mctx") (PVar "name") (PVar "loc") (PVar "v") (PVar "context")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localBindRefs")) (EBinOp "::" (ERecordCreate "LocalBinder" ((fa "lbName" (EApp (EVar "localSourceName") (EVar "name"))) (fa "lbLoc" (EVar "loc")) (fa "lbMono" (EVar "v")) (fa "lbContext" (EVar "context")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localBindRefs") "value"))))
(DTypeSig true "recordBinderType" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Bool") (TyCon "Unit"))))))))
(DFunDef false "recordBinderType" ((PVar "gctx") (PVar "bid") (PVar "name") (PVar "v") (PVar "arity") (PVar "signed")) (EMatch (EVar "bid") (arm (PCon "BinderId" PWild (PVar "i")) () (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "binderPending")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "PendingBinder") (EVar "bid")) (EApp (EVar "localSourceName") (EVar "name"))) (EVar "v")) (EVar "arity")) (EVar "signed")) (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value")))))))))
(DTypeSig false "instantiateCtorPattern" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Mono"))))
(DFunDef false "instantiateCtorPattern" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") PWild PWild (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "asub") (PVar "opened")) (EApp (EApp (EApp (EVar "freshAuthSubstOpening") (EVar "mctx")) (EVar "avars")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "openExistentials") (EVar "mctx")) (EVar "opened"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (EVar "asub")) (EVar "t")))))
(DTypeSig false "openExistentials" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit"))))
(DFunDef false "openExistentials" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "openExistentials" ((PVar "mctx") (PVar "cells")) (EBlock (DoExpr (EApp (EApp (EVar "markSourceless") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "map") (EVar "authvarId")) (EVar "cells")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EBinOp "++" (EVar "cells") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef") "value"))))))
(DTypeSig true "bindPat" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "bindPat" ((PVar "env") (PVar "pat") (PVar "own") (PVar "given")) (EBlock (DoLet false false (PVar "dyn") (EIf (EBinOp "&&" (EApp (EVar "patIsFlat") (EVar "pat")) (EApp (EVar "not") (EApp (EApp (EVar "headsClash") (EVar "own")) (EVar "given")))) (EFieldAccess (EVar "env") "teDyn") (EApp (EApp (EApp (EApp (EVar "meetingAt") (EVar "env")) (EFieldAccess (EVar "env") "teDyn")) (EVar "pat")) (EVar "given")))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "own")) (EVar "given")))))
(DTypeSig false "patIsFlat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patIsFlat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "patIsFlat") (EVar "p")))
(DFunDef false "patIsFlat" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")))) (EApp (EApp (EVar "allList") (EVar "patBindsAny")) (EVar "ps")))
(DFunDef false "patIsFlat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "&&" (EApp (EVar "patBindsAny") (EVar "h")) (EApp (EVar "patBindsAny") (EVar "t"))))
(DFunDef false "patIsFlat" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "True"))
(DFunDef false "patIsFlat" ((POr (PCon "PAs" PWild PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "POr" PWild))) (EVar "False"))
(DTypeSig false "meetingFields" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Mono") (TyCon "DynCtx"))))))
(DFunDef false "meetingFields" ((PVar "env") (PVar "at") (PVar "pats") (PVar "ctorType")) (EIf (EApp (EApp (EVar "allList") (EVar "patBindsAny")) (EVar "pats")) (EFieldAccess (EVar "env") "teDyn") (EIf (EVar "otherwise") (EBlock (DoLet false true (PVar "place") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EVar "peelArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "ctorType"))) (DoExpr (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EApp (EVar "placeOfClash") (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EVar "clashesIn") (EVar "env")) (EVar "pats")) (EVar "fields")))) (EVar "at"))))))) (DoExpr (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcBlame" (EApp (EVar "Some") (EVar "place"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "bindParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "bindParams" ((PVar "env") (PVar "pats") (PVar "owns0") (PVar "wants0")) (ELetGroup ((lgb "bindEach" (clause ((PCons (PVar "own") (PVar "owns")) (PCons (PVar "want") (PVar "wants"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EFieldAccess (EVar "env") "teDyn")) (EVar "own")) (EVar "want"))) (DoExpr (EApp (EApp (EVar "bindEach") (EVar "owns")) (EVar "wants"))))) (clause (PWild PWild) (ELit LUnit))) (lgb "go" (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "own") (PVar "owns")) (PCons (PVar "want") (PVar "wants"))) (EBlock (DoLet false false (PTuple (PVar "erred") PWild) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "p")) (EVar "own")) (EVar "want"))))) (DoExpr (EBinOp "::" (EIf (EVar "erred") (EVar "want") (EVar "own")) (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "owns")) (EVar "wants")))))) (clause (PWild (PVar "owns") PWild) (EVar "owns")))) (EIf (EApp (EApp (EVar "allList") (EVar "patBindsAny")) (EVar "pats")) (EBlock (DoExpr (EApp (EApp (EVar "bindEach") (EVar "owns0")) (EVar "wants0"))) (DoExpr (EVar "owns0"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EVar "pats")) (EVar "owns0")) (EVar "wants0")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "meetingAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DynCtx") (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyCon "DynCtx"))))))
(DFunDef false "meetingAt" ((PVar "env") (PVar "dyn") (PVar "pat") (PVar "given")) (EIf (EApp (EVar "patBindsAny") (EVar "pat")) (EVar "dyn") (EIf (EVar "otherwise") (EBlock (DoLet false true (PVar "place") (ELam ((PVar "a")) (ELam ((PVar "b")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EApp (EVar "placeOfClash") (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "patClashes") (EVar "env")) (EVar "None")) (EVar "pat")) (EVar "given")))) (EApp (EVar "patLoc") (EVar "pat")))))) (DoExpr (ERecordUpdate (EVar "dyn") ((fa "dcBlame" (EApp (EVar "Some") (EVar "place"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "patBindsAny" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patBindsAny" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLoc" PWild (PCon "PWild")))) (EVar "True"))
(DFunDef false "patBindsAny" (PWild) (EVar "False"))
(DData Private "PatClash" () ((variant "PatClash" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) ())
(DTypeSig false "placeOfClash" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "PatClash")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "placeOfClash" ((PVar "a") (PVar "b") (PVar "clashes")) (ELetGroup ((lgb "clashPlace" (clause ((PCon "PatClash" (PVar "loc") PWild PWild)) (EVar "loc"))) (lgb "met" (clause ((PCon "PatClash" PWild (PVar "own") (PVar "want"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "alike") (EVar "own")) (EVar "a")) (EApp (EApp (EVar "alike") (EVar "want")) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "alike") (EVar "own")) (EVar "b")) (EApp (EApp (EVar "alike") (EVar "want")) (EVar "a")))))) (lgb "alike" (clause ((PVar "x") (PVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "headsClash") (EVar "x")) (EVar "y")))))) (EApp (EApp (EVar "flatMap") (EVar "clashPlace")) (EApp (EApp (EVar "find") (EVar "met")) (EVar "clashes")))))
(DTypeSig false "patClashes" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "PatClash")))))))
(DFunDef false "patClashes" ((PVar "env") (PVar "place") (PVar "pat") (PVar "want")) (ELetGroup ((lgb "go" (clause (PWild (PCon "PLoc" (PVar "loc") (PVar "p"))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "loc"))) (EVar "p"))) (clause ((PVar "at") (POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PAnn" (PVar "p") PWild))) (EApp (EApp (EVar "go") (EVar "at")) (EVar "p"))) (clause ((PVar "at") (PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "go") (EVar "at"))) (EVar "ps"))) (clause (PWild (POr (PCon "PLit" (PCon "LInt" PWild)) (PCon "PRng" (PCon "LInt" PWild) PWild PWild) (PCon "PVar" PWild PWild PWild) (PCon "PWild"))) (EListLit)) (clause ((PVar "at") (POr (PCon "PLit" (PVar "l")) (PCon "PRng" (PVar "l") PWild PWild))) (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EApp (EVar "litType") (EVar "l"))) (EVar "want")) (ELam (PWild) (EListLit)))) (clause ((PVar "at") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EApp (EVar "tupleMono") (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "anyMono") (EVar "env")))) (EVar "ps")))) (EVar "want")) (EApp (EApp (EVar "clashesIn") (EVar "env")) (EVar "ps")))) (clause ((PVar "at") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EApp (EVar "listOf") (EApp (EVar "anyMono") (EVar "env")))) (EVar "want")) (ELam ((PVar "args")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "clashesIn") (EVar "env")) (EListLit (EVar "p"))) (EVar "args")))) (EVar "ps"))))) (clause ((PVar "at") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EApp (EVar "listOf") (EApp (EVar "anyMono") (EVar "env")))) (EVar "want")) (ELam ((PVar "args")) (EBinOp "++" (EApp (EApp (EApp (EVar "clashesIn") (EVar "env")) (EListLit (EVar "h"))) (EVar "args")) (EApp (EApp (EVar "go") (EVar "None")) (EVar "t")))))) (clause ((PVar "at") (PCon "PCon" (PVar "name") (PVar "org") (PVar "ps"))) (EMatch (EApp (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "org")) (EVar "name")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) () (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "funArity") (EVar "t"))) (EVar "t")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EVar "result")) (EVar "want")) (ELam ((PVar "args")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "peelArrows") (EApp (EVar "funArity") (EVar "t"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "clashesIn") (EVar "env")) (EVar "ps")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "typeAt") (EVar "env")) (EVar "result")) (EVar "args"))) (EVar "params")))))))))))) (clause ((PVar "at") (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") PWild)) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "RecordInfo" PWild PWild (PVar "result") (PVar "types") PWild)) () (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EVar "result")) (EVar "want")) (ELam ((PVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "fieldClashes") (EVar "env")) (ELam ((PVar "label")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "typeAt") (EVar "env")) (EVar "result")) (EVar "args"))) (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EVar "types")))))) (EVar "fields"))))))))) (EApp (EApp (EVar "go") (EVar "place")) (EVar "pat"))))
(DTypeSig false "fieldClashes" (TyFun (TyCon "TcEnv") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "PatClash"))))))
(DFunDef false "fieldClashes" ((PVar "env") (PVar "typeOf") (PCon "RecPatField" (PVar "label") (PVar "loc") PWild (PCon "Some" (PVar "p")))) (EMatch (EApp (EVar "typeOf") (EVar "label")) (arm (PCon "Some" (PVar "want")) () (EApp (EApp (EApp (EApp (EVar "patClashes") (EVar "env")) (EApp (EVar "writtenLoc") (EVar "loc"))) (EVar "p")) (EVar "want"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "fieldClashes" (PWild PWild (PCon "RecPatField" PWild PWild PWild (PCon "None"))) (EListLit))
(DTypeSig false "clashOr" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "PatClash"))) (TyApp (TyCon "List") (TyCon "PatClash")))))))
(DFunDef false "clashOr" ((PVar "at") (PVar "own") (PVar "want") (PVar "inside")) (EIf (EApp (EApp (EVar "headsClash") (EVar "own")) (EVar "want")) (EListLit (EApp (EApp (EApp (EVar "PatClash") (EVar "at")) (EVar "own")) (EVar "want"))) (EIf (EVar "otherwise") (EApp (EVar "inside") (EApp (EVar "spineArgs") (EVar "want"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "clashesIn" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "PatClash"))))))
(DFunDef false "clashesIn" ((PVar "env") (PVar "ps") (PVar "wants")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "p") (PVar "want"))) (EApp (EApp (EApp (EApp (EVar "patClashes") (EVar "env")) (EVar "None")) (EVar "p")) (EVar "want")))) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "wants"))))
(DTypeSig false "typeAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "typeAt" ((PVar "env") (PVar "result") (PVar "args") (PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "v") (PVar "arg"))) (EMatch (EApp (EVar "normalize") (EVar "v")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EVar "Some") (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EVar "arg")))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "zipL") (EApp (EVar "spineArgs") (EVar "result"))) (EVar "args")))) (EListLit)) (EListLit)) (EVar "t")))
(DTypeSig false "anyMono" (TyFun (TyCon "TcEnv") (TyCon "Mono")))
(DFunDef false "anyMono" ((PVar "env")) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))
(DTypeSig false "listOf" (TyFun (TyCon "Mono") (TyCon "Mono")))
(DFunDef false "listOf" ((PVar "t")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "t")))
(DTypeSig true "inferPat" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPat" ((PVar "env") (PVar "p")) (EBlock (DoExpr (EApp (EApp (EVar "checkOrCandidateCap") (EVar "env")) (EListLit (EVar "p")))) (DoExpr (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "p")))))
(DTypeSig true "inferPats" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPats" ((PVar "env") (PVar "ps")) (EBlock (DoExpr (EApp (EApp (EVar "checkOrCandidateCap") (EVar "env")) (EVar "ps"))) (DoExpr (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "ps")))))
(DTypeSig false "checkOrCandidateCap" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Unit"))))
(DFunDef false "checkOrCandidateCap" ((PVar "env") (PVar "ps")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "orCountProduct") (EVar "ps"))) (DoExpr (EIf (EBinOp ">" (EVar "n") (EVar "orCandidateCap")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TOrPatternTooMany")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (EVar "patLoc")) (EVar "ps"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EApp (EVar "orTooManyMsg") (EVar "n")) (EVar "orCandidateCap"))) (ELit LUnit)))))
(DTypeSig false "orCandidateCap" (TyCon "Int"))
(DFunDef false "orCandidateCap" () (ELit (LInt 256)))
(DTypeSig false "inferPatNode" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPatNode" ((PVar "env") (PCon "PLoc" (PVar "loc") (PVar "p"))) (EApp (EApp (EApp (EVar "inferPatAt") (EVar "env")) (EApp (EVar "Some") (EVar "loc"))) (EVar "p")))
(DFunDef false "inferPatNode" ((PVar "env") (PVar "p")) (EApp (EApp (EApp (EVar "inferPatAt") (EVar "env")) (EVar "None")) (EVar "p")))
(DTypeSig false "inferPatAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid"))) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "v")) (EListLit))) (DoExpr (ETuple (EVar "v") (EListLit (ETuple (EVar "x") (EApp (EVar "monoScheme") (EVar "v"))))))))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PWild")) (ETuple (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EListLit)))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PLit" (PCon "LInt" (PVar "n")))) (EApp (EApp (EApp (EVar "inferIntLitPat") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "at")) (EVar "n")))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PLit" (PCon "LU64" (PVar "hi") (PVar "lo")))) (EApp (EApp (EApp (EApp (EVar "inferU64LitPat") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "at")) (EVar "hi")) (EVar "lo")))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PLit" (PCon "LI64" (PVar "hi") (PVar "lo")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseBoxedLitPat") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LString "I64"))) (EApp (EApp (EVar "i64HalvesLiteral") (EVar "hi")) (EVar "lo"))) (EVar "at"))) (DoExpr (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "I64"))) (EListLit)))))
(DFunDef false "inferPatAt" ((PVar "_env") PWild (PCon "PLit" (PVar "l"))) (ETuple (EApp (EVar "litType") (EVar "l")) (EListLit)))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PCon" (PVar "name") (PVar "org") (PVar "pats"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferPatCon") (EVar "env")) (EVar "at")) (EVar "name")) (EVar "org")) (EVar "pats")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PTuple" (PVar "pats"))) (EApp (EApp (EVar "inferPatTuple") (EVar "env")) (EVar "pats")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "inferPatCons") (EVar "env")) (EVar "h")) (EVar "t")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PList" (PVar "pats"))) (EApp (EApp (EVar "inferPatList") (EVar "env")) (EVar "pats")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PAs" (PVar "x") (PVar "xloc") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferPatAs") (EVar "env")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "p")))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "inferPatRec") (EVar "env")) (EVar "at")) (EVar "name")) (EVar "org")) (EVar "fields")))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PRng" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EApp (EVar "inferPatRng") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "at")) (EVar "lo")) (EVar "hi")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "POr" (PVar "alts"))) (EApp (EApp (EVar "inferOrPat") (EVar "env")) (EVar "alts")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PLoc" (PVar "loc") (PVar "p"))) (EApp (EApp (EApp (EVar "inferPatAt") (EVar "env")) (EApp (EVar "Some") (EVar "loc"))) (EVar "p")))
(DFunDef false "inferPatAt" ((PVar "_env") PWild (PCon "PAnn" PWild PWild)) (EApp (EVar "panic") (ELit (LString "typecheck: unsupported pattern"))))
(DTypeSig false "inferOrPat" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferOrPat" ((PVar "env") (PList)) (ETuple (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EListLit)))
(DFunDef false "inferOrPat" ((PVar "env") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false false (PVar "fr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "first"))) (DoExpr (ETuple (EApp (EVar "fst") (EVar "fr")) (EApp (EApp (EApp (EApp (EVar "inferOrAlts") (EVar "env")) (EVar "fr")) (ELit (LInt 2))) (EVar "rest"))))))
(DTypeSig false "inferOrAlts" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferOrAlts" ((PVar "env") (PTuple (PVar "scrutTy") (PVar "binds0")) (PVar "k0") (PVar "alts0")) (ELetGroup ((lgb "go" (clause (PWild (PVar "binds") (PList)) (EVar "binds")) (clause ((PVar "k") (PVar "binds") (PCons (PVar "alt") (PVar "rest"))) (EBlock (DoLet false false (PVar "ar") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "alt"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EVar "meetingAt") (EVar "env")) (EFieldAccess (EVar "env") "teDyn")) (EVar "alt")) (EVar "scrutTy"))) (EVar "scrutTy")) (EApp (EVar "fst") (EVar "ar")))) (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "patLoc") (EVar "alt"))) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "joinOrBinder") (EVar "at")) (EVar "k")) (EApp (EVar "snd") (EVar "ar")))) (EVar "binds"))) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "binds0")) (EVar "alts0"))))
(DTypeSig false "joinOrBinder" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "joinOrBinder" ((PVar "env") (PVar "k") (PVar "binds") (PTuple (PVar "name") (PAs "scheme" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t1"))))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "binds")) (arm (PCon "None") () (ETuple (EVar "name") (EVar "scheme"))) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t2"))) () (EBlock (DoLet false false (PTuple (PVar "erred") (PVar "slot")) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EVar "operandSlot") (EFieldAccess (EVar "env") "teDyn")) (EVar "t1")) (EVar "t2"))))) (DoExpr (EIf (EVar "erred") (EBlock (DoLet false false (PTuple (PVar "first") (PVar "other")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EApp (EVar "normalize") (EVar "t1"))) (EApp (EVar "normalize") (EVar "t2")))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TOrPatternBinderTypes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the alternatives of an or-pattern must bind `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at one type, but alternative 1 binds it as "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " and alternative "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "")))))) (ELit LUnit))) (DoExpr (ETuple (EVar "name") (EApp (EVar "monoScheme") (EVar "slot"))))))))
(DTypeSig false "inferPatRng" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Lit") (TyFun (TyCon "Lit") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))))
(DFunDef false "inferPatRng" ((PVar "mctx") (PVar "at") (PCon "LInt" (PVar "lo")) (PCon "LInt" (PVar "hi"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "parkIntLit") (EVar "mctx")) (EVar "at")) (EVar "a")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "parkIntLit") (EVar "mctx")) (EVar "at")) (EVar "a")) (EVar "hi"))) (DoExpr (ETuple (EVar "a") (EListLit)))))
(DFunDef false "inferPatRng" ((PVar "_mctx") PWild (PCon "LByte" PWild) (PCon "LByte" PWild)) (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "U8"))) (EListLit)))
(DFunDef false "inferPatRng" ((PVar "_mctx") PWild (PCon "LChar" PWild) (PCon "LChar" PWild)) (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "Char"))) (EListLit)))
(DFunDef false "inferPatRng" ((PVar "mctx") (PVar "at") (PVar "lo") (PVar "hi")) (EBlock (DoExpr (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: ")) (EApp (EVar "$core.display") (EApp (EVar "ppMono") (EApp (EVar "litType") (EVar "lo"))))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EApp (EVar "ppMono") (EApp (EVar "litType") (EVar "hi"))))) (ELit (LString "")))) (EVar "None")) (EVar "None")) (EApp (EVar "TcClash") (EApp (EApp (EApp (EVar "Mismatched") (EApp (EVar "litType") (EVar "lo"))) (EApp (EVar "litType") (EVar "hi"))) (EVar "None")))))) (DoExpr (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "Int"))) (EListLit)))))
(DTypeSig false "inferPatRec" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "inferPatRec" ((PVar "env") (PVar "at") (PVar "name") (PVar "org") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TUnknownRecord")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EVar "unknownRecordMsg") (EVar "name")))) (DoExpr (ETuple (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EApp (EApp (EVar "bindRecPatFieldsFresh") (EVar "env")) (EVar "fields")))))) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EApp (EApp (EVar "inferPatRecWith") (EApp (EApp (EVar "envAtIfSome") (EVar "at")) (EVar "env"))) (EVar "name")) (EVar "ri")) (EVar "fields")))))
(DTypeSig false "bindRecPatFieldsFresh" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "bindRecPatFieldsFresh" ((PVar "env") (PVar "fields")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "field")) (EApp (EApp (EApp (EVar "inferRecPatFieldWith") (EVar "env")) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "field")))) (EVar "fields")))
(DTypeSig false "inferPatRecWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))))
(DFunDef false "inferPatRecWith" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "fields")) (EBlock (DoLet false false (PTuple (PVar "ir") (PVar "opened")) (EApp (EApp (EVar "instantiateRecordOpening") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ri"))) (DoExpr (EApp (EApp (EVar "openExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "opened"))) (DoExpr (ETuple (EApp (EVar "fst") (EVar "ir")) (EApp (EApp (EApp (EApp (EVar "inferRecPatFields") (EVar "env")) (EVar "rname")) (EApp (EVar "snd") (EVar "ir"))) (EVar "fields"))))))
(DTypeSig false "inferRecPatFields" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferRecPatFields" ((PVar "env") (PVar "rname") (PVar "fieldTypes") (PVar "xs0")) (ELetGroup ((lgb "written" (clause () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PCon "RecPatField" (PVar "f") PWild PWild PWild)) (EVar "f"))) (EVar "xs0"))) (EVar "omEmpty")))) (lgb "types" (clause () (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "filterList") (ELam ((PVar "ft")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "ft"))) (EVar "written")))) (EVar "fieldTypes")))) (EVar "omEmpty")))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PAs "field" (PCon "RecPatField" (PVar "fname") (PVar "loc") PWild PWild)) (PVar "rest"))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TRepeatedField")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "writtenLoc") (EVar "loc"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EApp (EVar "repeatedPatFieldMsg") (EVar "fname")) (EVar "rname"))) (ELit LUnit))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "inferRecPatField") (EVar "env")) (EVar "rname")) (EVar "types")) (EVar "field")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "fname")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "xs0"))))
(DTypeSig false "inferRecPatField" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Mono")) (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferRecPatField" ((PVar "env") (PVar "rname") (PVar "fieldTypes") (PAs "field" (PCon "RecPatField" (PVar "fname") (PVar "loc") PWild PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fname")) (EVar "fieldTypes")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TUnknownField")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "writtenLoc") (EVar "loc"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EVar "rname")))) (DoExpr (EApp (EApp (EApp (EVar "inferRecPatFieldWith") (EVar "env")) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "field"))))) (arm (PCon "Some" (PVar "ft")) () (EApp (EApp (EApp (EVar "inferRecPatFieldWith") (EVar "env")) (EVar "ft")) (EVar "field")))))
(DTypeSig false "inferRecPatFieldWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferRecPatFieldWith" ((PVar "env") (PVar "ft") (PCon "RecPatField" (PVar "fname") (PVar "loc") (PVar "bid") (PCon "None"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "fname")) (EApp (EVar "Some") (EVar "loc"))) (EVar "bid")) (EVar "ft")) (EListLit))) (DoExpr (EListLit (ETuple (EVar "fname") (EApp (EVar "monoScheme") (EVar "ft")))))))
(DFunDef false "inferRecPatFieldWith" ((PVar "env") (PVar "ft") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EBlock (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "p")) (EApp (EVar "fst") (EVar "pr"))) (EVar "ft"))) (DoExpr (EApp (EVar "snd") (EVar "pr")))))
(DTypeSig false "inferIntLitPat" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferIntLitPat" ((PVar "mctx") (PVar "at") (PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "parkIntLit") (EVar "mctx")) (EVar "at")) (EVar "a")) (EVar "n"))) (DoExpr (ETuple (EVar "a") (EListLit)))))
(DTypeSig false "parkIntLit" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "parkIntLit" ((PVar "mctx") (PVar "at") (PVar "a") (PVar "n")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitPending")) (EBinOp "::" (ETuple (EVar "a") (EVar "n") (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitPending") "value"))))
(DTypeSig true "takePatLits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "takePatLits" ((PVar "mctx") PWild) (EBlock (DoExpr (EApp (EApp (EVar "parkOpenedExistentials") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "saved") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitPending") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitPending")) (EListLit))) (DoExpr (EVar "saved"))))
(DTypeSig true "settlePatLits" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit")))))
(DFunDef false "settlePatLits" ((PVar "dyn") (PVar "at") (PVar "saved")) (EBlock (DoExpr (EApp (EApp (EVar "refuseOpenedExistentials") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "at"))) (DoExpr (EApp (EApp (EVar "settlePatLitsOnly") (EVar "dyn")) (EVar "saved")))))
(DTypeSig false "parkOpenedExistentials" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "parkOpenedExistentials" ((PVar "mctx") PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsStackRef")) (EBinOp "::" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsStackRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EListLit)))))
(DTypeSig true "takeOpenedExistentials" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "takeOpenedExistentials" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "opened") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EListLit))) (DoExpr (EVar "opened"))))
(DTypeSig false "refuseOpenedExistentials" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))
(DFunDef false "refuseOpenedExistentials" ((PVar "mctx") (PVar "at")) (EBlock (DoLet false false (PVar "opened") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef") "value")) (DoExpr (EMatch (EVar "opened") (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "cell") PWild) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityExistentialScope")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EVar "existentialScopeMsg") (EApp (EVar "authvarName") (EVar "cell"))))))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsStackRef") "value") (arm (PCons (PVar "outer") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EVar "outer"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsStackRef")) (EVar "rest"))))) (arm (PList) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EListLit)))))))
(DTypeSig false "settlePatLitsOnly" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "settlePatLitsOnly" ((PVar "dyn") (PVar "saved")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "settlePatLitsGo") (EVar "dyn")) (EVar "False")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitPending") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitPending")) (EVar "saved")))))
(DTypeSig false "settlePatLitsGo" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit")))))
(DFunDef false "settlePatLitsGo" ((PVar "dyn") (PVar "final") (PVar "xs0")) (ELetGroup ((lgb "here" (clause ((PVar "loc")) (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (ERecordUpdate (EVar "dyn") ((fa "dcDo" (EVar "None"))))))) (lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "a") (PVar "n") (PVar "loc")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isTaggedFixedHead") (EVar "tag")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "numlitRanges")) (EBinOp "::" (ETuple (EVar "a") (EVar "n") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "numlitRanges") "value")))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isBoxed64Head") (EVar "tag")))) (EApp (EApp (EApp (EApp (EVar "refuseBoxedLitPat") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "tag")) (EApp (EVar "intToString") (EVar "n"))) (EVar "loc"))) (arm (PCon "TVar" PWild) () (EIf (EVar "final") (EApp (EApp (EApp (EVar "unifyIn") (EApp (EVar "here") (EVar "loc"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitDeferred")) (EBinOp "::" (ETuple (EVar "a") (EVar "n") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitDeferred") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitOpen")) (EBinOp "::" (EVar "a") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitOpen") "value"))))))) (arm PWild () (EApp (EApp (EApp (EVar "unifyIn") (EApp (EVar "here") (EVar "loc"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "a"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "settleDeferredPatLits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "settleDeferredPatLits" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "deferred") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitDeferred") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitDeferred")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen")) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLitsGo") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "True")) (EVar "deferred")))))
(DTypeSig false "refuseBoxedLitPat" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "refuseBoxedLitPat" ((PVar "mctx") (PVar "tag") (PVar "lit") (PVar "loc")) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EVar "boxedLitPatMsg") (EVar "tag")) (EVar "lit"))) (EApp (EVar "Some") (EApp (EVar "boxedLitPatHelp") (EVar "lit")))) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig false "inferU64LitPat" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))))
(DFunDef false "inferU64LitPat" ((PVar "mctx") (PVar "at") (PVar "hi") (PVar "lo")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseBoxedLitPat") (EVar "mctx")) (ELit (LString "U64"))) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo")))) (EVar "at"))) (DoExpr (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "U64"))) (EListLit)))))
(DTypeSig false "inferPatCon" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "inferPatCon" ((PVar "env") (PVar "at") (PVar "name") (PVar "org") (PVar "pats")) (EMatch (EApp (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "org")) (EVar "name")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TUnknownCtor")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EVar "unknownCtorMsg") (EVar "name")))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "pats"))) (DoExpr (ETuple (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EApp (EVar "snd") (EVar "pr")))))) (arm (PCon "Some" (PVar "scheme")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferPatConWith") (EVar "env")) (EVar "at")) (EVar "name")) (EVar "scheme")) (EVar "pats")))))
(DTypeSig false "inferPatConWith" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "inferPatConWith" ((PVar "env") (PVar "at") (PVar "name") (PVar "scheme") (PVar "pats")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "ctorType") (EApp (EApp (EVar "instantiateCtorPattern") (EVar "mctx")) (EVar "scheme"))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "pats"))) (DoLet false false (PTuple (PVar "takes") (PVar "got")) (ETuple (EApp (EVar "funArity") (EVar "ctorType")) (EApp (EVar "length") (EVar "pats")))) (DoExpr (EIf (EBinOp "/=" (EVar "takes") (EVar "got")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TPatternArity")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EApp (EVar "patternArityMsg") (EVar "name")) (EVar "takes")) (EVar "got")))) (DoExpr (ETuple (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EVar "snd") (EVar "pr"))))) (EBlock (DoLet false false (PVar "resultVar") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EVar "meetingFields") (EVar "env")) (EVar "at")) (EVar "pats")) (EVar "ctorType"))) (EVar "ctorType")) (EApp (EApp (EVar "foldrFun") (EApp (EVar "fst") (EVar "pr"))) (EVar "resultVar")))) (DoExpr (ETuple (EVar "resultVar") (EApp (EVar "snd") (EVar "pr")))))))))
(DTypeSig false "inferPatsNode" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPatsNode" ((PVar "_env") (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "inferPatsNode" ((PVar "env") (PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "p"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "ps"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "fst") (EVar "pr")) (EApp (EVar "fst") (EVar "rest"))) (EBinOp "++" (EApp (EVar "snd") (EVar "pr")) (EApp (EVar "snd") (EVar "rest")))))))
(DTypeSig false "inferPatTuple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPatTuple" ((PVar "env") (PVar "pats")) (EBlock (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "pats"))) (DoExpr (ETuple (EApp (EVar "tupleMono") (EApp (EVar "fst") (EVar "pr"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "inferPatCons" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferPatCons" ((PVar "env") (PVar "h") (PVar "t")) (EBlock (DoLet false false (PVar "hr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "h"))) (DoLet false false (PVar "tr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "t"))) (DoLet false false (PVar "listTy") (EApp (EVar "listOf") (EApp (EVar "fst") (EVar "hr")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EVar "meetingAt") (EVar "env")) (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "listTy"))) (EApp (EVar "fst") (EVar "tr"))) (EVar "listTy"))) (DoExpr (ETuple (EVar "listTy") (EBinOp "++" (EApp (EVar "snd") (EVar "hr")) (EApp (EVar "snd") (EVar "tr")))))))
(DTypeSig false "inferPatList" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPatList" ((PVar "env") (PVar "pats")) (EBlock (DoLet false false (PVar "elem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "p") (PVar "t"))) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EVar "meetingAt") (EVar "env")) (EFieldAccess (EVar "env") "teDyn")) (EVar "p")) (EVar "elem"))) (EVar "elem")) (EVar "t")))) (EApp (EApp (EVar "zipL") (EVar "pats")) (EApp (EVar "fst") (EVar "pr"))))) (DoExpr (ETuple (EApp (EVar "listOf") (EVar "elem")) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "inferPatAs" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderId") (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "inferPatAs" ((PVar "env") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "p")) (EBlock (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EApp (EVar "fst") (EVar "pr"))) (EListLit))) (DoExpr (ETuple (EApp (EVar "fst") (EVar "pr")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "monoScheme") (EApp (EVar "fst") (EVar "pr")))) (EApp (EVar "snd") (EVar "pr")))))))
(DTypeSig true "extendPatVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv")))))
(DFunDef false "extendPatVars" ((PVar "env") (PVar "pats") (PVar "binders")) (EApp (EApp (EApp (EVar "fold") (EVar "builtBy")) (EApp (EApp (EVar "extendLocalVars") (EVar "env")) (EVar "binders"))) (EApp (EApp (EVar "ctorBoundAll") (EVar "pats")) (EListLit))))
(DTypeSig false "ctorBoundAll" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CtorBound")) (TyApp (TyCon "List") (TyCon "CtorBound")))))
(DFunDef false "ctorBoundAll" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ctorBoundAll" ((PCons (PVar "p") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EApp (EApp (EVar "ctorBoundAll") (EVar "rest")) (EVar "acc"))))
(DTypeAlias false "CtorBound" () (TyTuple (TyCon "String") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))
(DTypeSig false "ctorBoundOnto" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CtorBound")) (TyApp (TyCon "List") (TyCon "CtorBound")))))
(DFunDef false "ctorBoundOnto" ((PCon "PAs" (PVar "x") PWild (PVar "binder") (PVar "p")) (PVar "acc")) (EMatch (EApp (EVar "headCtor") (EVar "p")) (arm (PCon "Some" (PVar "ctor")) () (EBinOp "::" (ETuple (EVar "x") (ETuple (EVar "binder") (EVar "ctor"))) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EVar "acc")))))
(DFunDef false "ctorBoundOnto" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps"))) (PVar "acc")) (EApp (EApp (EVar "ctorBoundAll") (EVar "ps")) (EVar "acc")))
(DFunDef false "ctorBoundOnto" ((PCon "PCons" (PVar "h") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "h")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "t")) (EVar "acc"))))
(DFunDef false "ctorBoundOnto" ((PCon "PRec" PWild PWild (PVar "fields") PWild) (PVar "acc")) (EApp (EApp (EVar "ctorBoundFields") (EVar "fields")) (EVar "acc")))
(DFunDef false "ctorBoundOnto" ((PCon "POr" (PList)) (PVar "acc")) (EVar "acc"))
(DFunDef false "ctorBoundOnto" ((PCon "POr" (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "map") (ELam ((PVar "alt")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "alt")) (EListLit)))) (EVar "rest"))) (DoLet false true (PVar "same") (ELam ((PVar "x")) (ELam ((PVar "ctor")) (ELam ((PTuple (PVar "y") (PTuple PWild (PVar "other")))) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EVar "ctor") (EVar "other"))))))) (DoLet false true (PVar "agreed") (ELam ((PTuple (PVar "x") (PTuple PWild (PVar "ctor")))) (EApp (EApp (EVar "allList") (EApp (EVar "anyList") (EApp (EApp (EVar "same") (EVar "x")) (EVar "ctor")))) (EVar "others")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filterList") (EVar "agreed")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EListLit))) (EVar "acc")))))
(DFunDef false "ctorBoundOnto" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p"))) (PVar "acc")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EVar "acc")))
(DFunDef false "ctorBoundOnto" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "ctorBoundFields" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyCon "CtorBound")) (TyApp (TyCon "List") (TyCon "CtorBound")))))
(DFunDef false "ctorBoundFields" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ctorBoundFields" ((PCons (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p"))) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EApp (EApp (EVar "ctorBoundFields") (EVar "rest")) (EVar "acc"))))
(DFunDef false "ctorBoundFields" ((PCons (PCon "RecPatField" PWild PWild PWild (PCon "None")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ctorBoundFields") (EVar "rest")) (EVar "acc")))
(DTypeSig false "headCtor" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "headCtor" ((POr (PCon "PCon" (PVar "name") (PVar "origin") PWild) (PCon "PRec" (PVar "name") (PVar "origin") PWild PWild))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "name")))
(DFunDef false "headCtor" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "headCtor") (EVar "p")))
(DFunDef false "headCtor" ((PCon "POr" (PCons (PVar "p") (PVar "rest")))) (EMatch (EApp (EVar "headCtor") (EVar "p")) (arm (PCon "Some" (PVar "ctor")) ((GBool (EApp (EApp (EVar "allList") (ELam ((PVar "alt")) (EBinOp "==" (EApp (EVar "headCtor") (EVar "alt")) (EApp (EVar "Some") (EVar "ctor"))))) (EVar "rest")))) (EApp (EVar "Some") (EVar "ctor"))) (arm PWild () (EVar "None"))))
(DFunDef false "headCtor" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList)))) (EVar "None"))
(DFunDef false "headCtor" ((POr (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild))) (EVar "None"))
(DTypeSig true "patOpensExistentials" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PCon" (PVar "name") (PVar "org") (PVar "pats"))) (EBinOp "||" (EApp (EApp (EVar "ctorHasExistentials") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "org")) (EVar "name"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patOpensExistentials") (EVar "env"))) (EVar "pats"))))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") PWild)) (EBinOp "||" (EApp (EApp (EVar "recordHasExistentials") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org"))) (EApp (EApp (EVar "anyList") (EApp (EVar "recPatFieldOpens") (EVar "env"))) (EVar "fields"))))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PTuple" (PVar "pats"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patOpensExistentials") (EVar "env"))) (EVar "pats")))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PList" (PVar "pats"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patOpensExistentials") (EVar "env"))) (EVar "pats")))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "h")) (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "t"))))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "p")))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "POr" (PVar "alts"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patOpensExistentials") (EVar "env"))) (EVar "alts")))
(DFunDef false "patOpensExistentials" ((PVar "env") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "p")))
(DFunDef false "patOpensExistentials" ((PVar "_env") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "False"))
(DTypeSig false "recPatFieldOpens" (TyFun (TyCon "TcEnv") (TyFun (TyCon "RecPatField") (TyCon "Bool"))))
(DFunDef false "recPatFieldOpens" ((PVar "env") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "p")))
(DFunDef false "recPatFieldOpens" ((PVar "_env") PWild) (EVar "False"))
(DTypeSig false "ctorHasExistentials" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Scheme")) (TyCon "Bool"))))
(DFunDef false "ctorHasExistentials" ((PVar "gctx") (PCon "Some" (PCon "Forall" PWild PWild (PVar "avars") PWild PWild PWild))) (EApp (EApp (EVar "anyExistential") (EVar "gctx")) (EVar "avars")))
(DFunDef false "ctorHasExistentials" ((PVar "_gctx") (PCon "None")) (EVar "False"))
(DTypeSig false "recordHasExistentials" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "RecordInfo")) (TyCon "Bool"))))
(DFunDef false "recordHasExistentials" ((PVar "gctx") (PCon "Some" (PCon "RecordInfo" PWild (PVar "authIds") PWild PWild PWild))) (EApp (EApp (EVar "anyExistential") (EVar "gctx")) (EVar "authIds")))
(DFunDef false "recordHasExistentials" ((PVar "_gctx") (PCon "None")) (EVar "False"))
(DTypeSig false "anyExistential" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "anyExistential" ((PVar "gctx") (PVar "ids")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "ctorExistentialsRef") "value")))) (EVar "ids")))
(DTypeSig true "openExistentialScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "ExistentialScope"))))
(DFunDef false "openExistentialScope" ((PVar "_mctx") (PList)) (EApp (EApp (EVar "ExistentialScope") (EListLit)) (ELit (LInt 0))))
(DFunDef false "openExistentialScope" ((PVar "mctx") (PVar "opened")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "raiseAuthvarLevel") (EVar "level"))) (EVar "opened"))) (DoExpr (EApp (EApp (EVar "ExistentialScope") (EVar "opened")) (EVar "level")))))
(DTypeSig true "closeExistentialScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ExistentialScope") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "closeExistentialScope" ((PVar "_mctx") (PCon "ExistentialScope" (PList) PWild) PWild PWild) (ELit LUnit))
(DFunDef false "closeExistentialScope" ((PVar "mctx") (PCon "ExistentialScope" (PVar "opened") (PVar "level")) (PVar "t") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "inValue") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EIf (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "inValue")) (EBinOp "<" (EApp (EVar "authvarLevel") (EVar "cell")) (EVar "level"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef") "value")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityEscape")) (EVar "loc")) (EApp (EVar "existentialEscapeMsg") (EApp (EVar "authvarName") (EVar "cell")))))) (EApp (EApp (EVar "raiseAuthvarLevel") (EApp (EVar "closedLevel") (EVar "level"))) (EVar "cell"))))) (EVar "opened"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "inValue")))) (EVar "opened"))) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "t")) (ELit LUnit)))))
(DTypeSig false "instantiateRecordOpening" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RecordInfo") (TyTuple (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "instantiateRecordOpening" ((PVar "mctx") (PCon "RecordInfo" (PVar "paramIds") (PVar "authIds") (PVar "result") (PVar "fields") PWild)) (EBlock (DoLet false false (PVar "subst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "paramIds"))) (DoLet false false (PVar "esub") (EApp (EApp (EVar "freshRecordRows") (EVar "mctx")) (EVar "result"))) (DoLet false false (PTuple (PVar "asub") (PVar "opened")) (EApp (EApp (EApp (EVar "freshAuthSubstOpeningIn") (EVar "mctx")) (EVar "authIds")) (EApp (EApp (EApp (EVar "recordAuthCells") (EVar "authIds")) (EVar "result")) (EVar "fields")))) (DoExpr (ETuple (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "result")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substField") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "subst")) (EVar "esub")) (EVar "asub"))) (EVar "fields"))) (EVar "opened")))))
(DTypeSig false "substField" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyFun (TyTuple (TyCon "String") (TyCon "Mono")) (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "substField" ((PVar "gctx") (PVar "subst") (PVar "esub") (PVar "asub") (PTuple (PVar "fn") (PVar "fm"))) (ETuple (EVar "fn") (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "fm"))))
(DTypeSig true "recordLetBindType" (TyFun (TyCon "GraphCtx") (TyFun (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary"))) (TyCon "Unit"))))
(DFunDef false "recordLetBindType" ((PVar "gctx") (PTuple (PCon "LetBind" (PVar "name") PWild PWild (PVar "bid")) (PTuple PWild (PVar "summary")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordBinderType") (EVar "gctx")) (EVar "bid")) (EVar "name")) (EFieldAccess (EVar "summary") "bsValue")) (EApp (EVar "Some") (EFieldAccess (EVar "summary") "bsArity"))) (EVar "False")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "builtBy" false) (mem "extendLocalVars" false) (mem "lookupCtor" false) (mem "lookupHeadRecord" false))))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "freshAuthSubstOpening" false) (mem "freshAuthSubstOpeningIn" false) (mem "freshSubst" false) (mem "freshEffSubst" false) (mem "freshRecordRows" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "localSourceName" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "boxedLitPatHelp" false) (mem "boxedLitPatMsg" false) (mem "existentialEscapeMsg" false) (mem "existentialScopeMsg" false) (mem "orTooManyMsg" false) (mem "patternArityMsg" false) (mem "unknownCtorMsg" false) (mem "unknownFieldMsg" false) (mem "unknownRecordMsg" false) (mem "repeatedPatFieldMsg" false) (mem "mismatchSides" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindFrom" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" false) (mem "dynFor" false) (mem "ExistentialScope" true) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "TcEnv" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false) (mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "recordOncePerBinding" false) (mem "recordTypeError" false) (mem "typeScopeHere" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "markSourceless" false))))
(DUse false (UseGroup ("types" "tc_unify_into") ((mem "operandSlot" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "RecordInfo" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false) (mem "envAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "foldrFun" false) (mem "funArity" false) (mem "headsClash" false) (mem "litType" false) (mem "monoScheme" false) (mem "peelArrows" false) (mem "recordAuthCells" false) (mem "resultAfterArrows" false) (mem "spineArgs" false) (mem "substMono" false) (mem "tconBuiltin" false) (mem "tupleMono" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "PendingBinder" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "LocalBinder" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "enterLevel" false) (mem "freshVar" false) (mem "lowerToCurrent" false) (mem "raiseAuthvarLevel" false))))
(DUse false (UseGroup ("types" "tc_deferred") ((mem "exitLevel" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authvarId" false) (mem "authvarLevel" false) (mem "authvarName" false) (mem "closedLevel" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Ident" false) (mem "LetBind" true) (mem "Lit" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "RecPatField" true) (mem "TyConOrigin" false) (mem "mkIdent" false) (mem "isBoxed64Head" false) (mem "isTaggedFixedHead" false) (mem "orCountProduct" false) (mem "orElseLoc" false) (mem "patLoc" false) (mem "writtenLoc" false))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "VecObl" false) (mem "normalize" false) (mem "ppMono" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "i64HalvesLiteral" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "u64HalvesHex" false) (mem "zipL" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "findMap" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Effvar" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DTypeSig true "recordLocalBind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "BinderId") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit"))))))))
(DFunDef false "recordLocalBind" ((PVar "mctx") (PVar "name") (PVar "loc") (PVar "bid") (PVar "v") (PVar "context")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordBinderType") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "bid")) (EVar "name")) (EVar "v")) (EVar "None")) (EVar "False"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordHoverBinder") (EVar "mctx")) (EVar "name")) (EVar "loc")) (EVar "v")) (EVar "context")))))
(DTypeSig true "recordHoverBinder" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Unit")))))))
(DFunDef false "recordHoverBinder" ((PVar "mctx") (PVar "name") (PVar "loc") (PVar "v") (PVar "context")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localBindRefs")) (EBinOp "::" (ERecordCreate "LocalBinder" ((fa "lbName" (EApp (EVar "localSourceName") (EVar "name"))) (fa "lbLoc" (EVar "loc")) (fa "lbMono" (EVar "v")) (fa "lbContext" (EVar "context")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "localBindRefs") "value"))))
(DTypeSig true "recordBinderType" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Bool") (TyCon "Unit"))))))))
(DFunDef false "recordBinderType" ((PVar "gctx") (PVar "bid") (PVar "name") (PVar "v") (PVar "arity") (PVar "signed")) (EMatch (EVar "bid") (arm (PCon "BinderId" PWild (PVar "i")) () (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "g") "binderPending")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "PendingBinder") (EVar "bid")) (EApp (EVar "localSourceName") (EVar "name"))) (EVar "v")) (EVar "arity")) (EVar "signed")) (EFieldAccess (EFieldAccess (EVar "g") "binderPending") "value")))))))))
(DTypeSig false "instantiateCtorPattern" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Mono"))))
(DFunDef false "instantiateCtorPattern" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") PWild PWild (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "asub") (PVar "opened")) (EApp (EApp (EApp (EVar "freshAuthSubstOpening") (EVar "mctx")) (EVar "avars")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "openExistentials") (EVar "mctx")) (EVar "opened"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (EVar "asub")) (EVar "t")))))
(DTypeSig false "openExistentials" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit"))))
(DFunDef false "openExistentials" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "openExistentials" ((PVar "mctx") (PVar "cells")) (EBlock (DoExpr (EApp (EApp (EVar "markSourceless") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EMethodRef "map") (EVar "authvarId")) (EVar "cells")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EBinOp "++" (EVar "cells") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef") "value"))))))
(DTypeSig true "bindPat" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "bindPat" ((PVar "env") (PVar "pat") (PVar "own") (PVar "given")) (EBlock (DoLet false false (PVar "dyn") (EIf (EBinOp "&&" (EApp (EVar "patIsFlat") (EVar "pat")) (EApp (EVar "not") (EApp (EApp (EVar "headsClash") (EVar "own")) (EVar "given")))) (EFieldAccess (EVar "env") "teDyn") (EApp (EApp (EApp (EApp (EVar "meetingAt") (EVar "env")) (EFieldAccess (EVar "env") "teDyn")) (EVar "pat")) (EVar "given")))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "dyn")) (EVar "own")) (EVar "given")))))
(DTypeSig false "patIsFlat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patIsFlat" ((PCon "PLoc" PWild (PVar "p"))) (EApp (EVar "patIsFlat") (EVar "p")))
(DFunDef false "patIsFlat" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")))) (EApp (EApp (EVar "allList") (EVar "patBindsAny")) (EVar "ps")))
(DFunDef false "patIsFlat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "&&" (EApp (EVar "patBindsAny") (EVar "h")) (EApp (EVar "patBindsAny") (EVar "t"))))
(DFunDef false "patIsFlat" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "True"))
(DFunDef false "patIsFlat" ((POr (PCon "PAs" PWild PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "POr" PWild))) (EVar "False"))
(DTypeSig false "meetingFields" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Mono") (TyCon "DynCtx"))))))
(DFunDef false "meetingFields" ((PVar "env") (PVar "at") (PVar "pats") (PVar "ctorType")) (EIf (EApp (EApp (EVar "allList") (EVar "patBindsAny")) (EVar "pats")) (EFieldAccess (EVar "env") "teDyn") (EIf (EVar "otherwise") (EBlock (DoLet false true (PVar "place") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EVar "peelArrows") (EApp (EVar "listLen") (EVar "pats"))) (EVar "ctorType"))) (DoExpr (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EApp (EVar "placeOfClash") (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EVar "clashesIn") (EVar "env")) (EVar "pats")) (EVar "fields")))) (EVar "at"))))))) (DoExpr (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcBlame" (EApp (EVar "Some") (EVar "place"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "bindParams" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "bindParams" ((PVar "env") (PVar "pats") (PVar "owns0") (PVar "wants0")) (ELetGroup ((lgb "bindEach" (clause ((PCons (PVar "own") (PVar "owns")) (PCons (PVar "want") (PVar "wants"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EFieldAccess (EVar "env") "teDyn")) (EVar "own")) (EVar "want"))) (DoExpr (EApp (EApp (EVar "bindEach") (EVar "owns")) (EVar "wants"))))) (clause (PWild PWild) (ELit LUnit))) (lgb "go" (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "own") (PVar "owns")) (PCons (PVar "want") (PVar "wants"))) (EBlock (DoLet false false (PTuple (PVar "erred") PWild) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "p")) (EVar "own")) (EVar "want"))))) (DoExpr (EBinOp "::" (EIf (EVar "erred") (EVar "want") (EVar "own")) (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "owns")) (EVar "wants")))))) (clause (PWild (PVar "owns") PWild) (EVar "owns")))) (EIf (EApp (EApp (EVar "allList") (EVar "patBindsAny")) (EVar "pats")) (EBlock (DoExpr (EApp (EApp (EVar "bindEach") (EVar "owns0")) (EVar "wants0"))) (DoExpr (EVar "owns0"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EVar "pats")) (EVar "owns0")) (EVar "wants0")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "meetingAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DynCtx") (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyCon "DynCtx"))))))
(DFunDef false "meetingAt" ((PVar "env") (PVar "dyn") (PVar "pat") (PVar "given")) (EIf (EApp (EVar "patBindsAny") (EVar "pat")) (EVar "dyn") (EIf (EVar "otherwise") (EBlock (DoLet false true (PVar "place") (ELam ((PVar "a")) (ELam ((PVar "b")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EApp (EVar "placeOfClash") (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "patClashes") (EVar "env")) (EVar "None")) (EVar "pat")) (EVar "given")))) (EApp (EVar "patLoc") (EVar "pat")))))) (DoExpr (ERecordUpdate (EVar "dyn") ((fa "dcBlame" (EApp (EVar "Some") (EVar "place"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "patBindsAny" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patBindsAny" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLoc" PWild (PCon "PWild")))) (EVar "True"))
(DFunDef false "patBindsAny" (PWild) (EVar "False"))
(DData Private "PatClash" () ((variant "PatClash" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) ())
(DTypeSig false "placeOfClash" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "PatClash")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "placeOfClash" ((PVar "a") (PVar "b") (PVar "clashes")) (ELetGroup ((lgb "clashPlace" (clause ((PCon "PatClash" (PVar "loc") PWild PWild)) (EVar "loc"))) (lgb "met" (clause ((PCon "PatClash" PWild (PVar "own") (PVar "want"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "alike") (EVar "own")) (EVar "a")) (EApp (EApp (EVar "alike") (EVar "want")) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "alike") (EVar "own")) (EVar "b")) (EApp (EApp (EVar "alike") (EVar "want")) (EVar "a")))))) (lgb "alike" (clause ((PVar "x") (PVar "y")) (EApp (EVar "not") (EApp (EApp (EVar "headsClash") (EVar "x")) (EVar "y")))))) (EApp (EApp (EDictApp "flatMap") (EVar "clashPlace")) (EApp (EApp (EDictApp "find") (EVar "met")) (EVar "clashes")))))
(DTypeSig false "patClashes" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "PatClash")))))))
(DFunDef false "patClashes" ((PVar "env") (PVar "place") (PVar "pat") (PVar "want")) (ELetGroup ((lgb "go" (clause (PWild (PCon "PLoc" (PVar "loc") (PVar "p"))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "loc"))) (EVar "p"))) (clause ((PVar "at") (POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PAnn" (PVar "p") PWild))) (EApp (EApp (EVar "go") (EVar "at")) (EVar "p"))) (clause ((PVar "at") (PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "go") (EVar "at"))) (EVar "ps"))) (clause (PWild (POr (PCon "PLit" (PCon "LInt" PWild)) (PCon "PRng" (PCon "LInt" PWild) PWild PWild) (PCon "PVar" PWild PWild PWild) (PCon "PWild"))) (EListLit)) (clause ((PVar "at") (POr (PCon "PLit" (PVar "l")) (PCon "PRng" (PVar "l") PWild PWild))) (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EApp (EVar "litType") (EVar "l"))) (EVar "want")) (ELam (PWild) (EListLit)))) (clause ((PVar "at") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EApp (EVar "tupleMono") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "anyMono") (EVar "env")))) (EVar "ps")))) (EVar "want")) (EApp (EApp (EVar "clashesIn") (EVar "env")) (EVar "ps")))) (clause ((PVar "at") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EApp (EVar "listOf") (EApp (EVar "anyMono") (EVar "env")))) (EVar "want")) (ELam ((PVar "args")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "clashesIn") (EVar "env")) (EListLit (EVar "p"))) (EVar "args")))) (EVar "ps"))))) (clause ((PVar "at") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EApp (EVar "listOf") (EApp (EVar "anyMono") (EVar "env")))) (EVar "want")) (ELam ((PVar "args")) (EBinOp "++" (EApp (EApp (EApp (EVar "clashesIn") (EVar "env")) (EListLit (EVar "h"))) (EVar "args")) (EApp (EApp (EVar "go") (EVar "None")) (EVar "t")))))) (clause ((PVar "at") (PCon "PCon" (PVar "name") (PVar "org") (PVar "ps"))) (EMatch (EApp (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "org")) (EVar "name")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) () (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "resultAfterArrows") (EApp (EVar "funArity") (EVar "t"))) (EVar "t")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EVar "result")) (EVar "want")) (ELam ((PVar "args")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "peelArrows") (EApp (EVar "funArity") (EVar "t"))) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "clashesIn") (EVar "env")) (EVar "ps")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "typeAt") (EVar "env")) (EVar "result")) (EVar "args"))) (EVar "params")))))))))))) (clause ((PVar "at") (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") PWild)) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "RecordInfo" PWild PWild (PVar "result") (PVar "types") PWild)) () (EApp (EApp (EApp (EApp (EVar "clashOr") (EVar "at")) (EVar "result")) (EVar "want")) (ELam ((PVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "fieldClashes") (EVar "env")) (ELam ((PVar "label")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "typeAt") (EVar "env")) (EVar "result")) (EVar "args"))) (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EVar "types")))))) (EVar "fields"))))))))) (EApp (EApp (EVar "go") (EVar "place")) (EVar "pat"))))
(DTypeSig false "fieldClashes" (TyFun (TyCon "TcEnv") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono"))) (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "PatClash"))))))
(DFunDef false "fieldClashes" ((PVar "env") (PVar "typeOf") (PCon "RecPatField" (PVar "label") (PVar "loc") PWild (PCon "Some" (PVar "p")))) (EMatch (EApp (EVar "typeOf") (EVar "label")) (arm (PCon "Some" (PVar "want")) () (EApp (EApp (EApp (EApp (EVar "patClashes") (EVar "env")) (EApp (EVar "writtenLoc") (EVar "loc"))) (EVar "p")) (EVar "want"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "fieldClashes" (PWild PWild (PCon "RecPatField" PWild PWild PWild (PCon "None"))) (EListLit))
(DTypeSig false "clashOr" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "PatClash"))) (TyApp (TyCon "List") (TyCon "PatClash")))))))
(DFunDef false "clashOr" ((PVar "at") (PVar "own") (PVar "want") (PVar "inside")) (EIf (EApp (EApp (EVar "headsClash") (EVar "own")) (EVar "want")) (EListLit (EApp (EApp (EApp (EVar "PatClash") (EVar "at")) (EVar "own")) (EVar "want"))) (EIf (EVar "otherwise") (EApp (EVar "inside") (EApp (EVar "spineArgs") (EVar "want"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "clashesIn" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "PatClash"))))))
(DFunDef false "clashesIn" ((PVar "env") (PVar "ps") (PVar "wants")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "p") (PVar "want"))) (EApp (EApp (EApp (EApp (EVar "patClashes") (EVar "env")) (EVar "None")) (EVar "p")) (EVar "want")))) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "wants"))))
(DTypeSig false "typeAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "typeAt" ((PVar "env") (PVar "result") (PVar "args") (PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "v") (PVar "arg"))) (EMatch (EApp (EVar "normalize") (EVar "v")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EVar "Some") (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EVar "arg")))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "zipL") (EApp (EVar "spineArgs") (EVar "result"))) (EVar "args")))) (EListLit)) (EListLit)) (EVar "t")))
(DTypeSig false "anyMono" (TyFun (TyCon "TcEnv") (TyCon "Mono")))
(DFunDef false "anyMono" ((PVar "env")) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)))
(DTypeSig false "listOf" (TyFun (TyCon "Mono") (TyCon "Mono")))
(DFunDef false "listOf" ((PVar "t")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "List")))) (EVar "t")))
(DTypeSig true "inferPat" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPat" ((PVar "env") (PVar "p")) (EBlock (DoExpr (EApp (EApp (EVar "checkOrCandidateCap") (EVar "env")) (EListLit (EVar "p")))) (DoExpr (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "p")))))
(DTypeSig true "inferPats" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPats" ((PVar "env") (PVar "ps")) (EBlock (DoExpr (EApp (EApp (EVar "checkOrCandidateCap") (EVar "env")) (EVar "ps"))) (DoExpr (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "ps")))))
(DTypeSig false "checkOrCandidateCap" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Unit"))))
(DFunDef false "checkOrCandidateCap" ((PVar "env") (PVar "ps")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "orCountProduct") (EVar "ps"))) (DoExpr (EIf (EBinOp ">" (EVar "n") (EVar "orCandidateCap")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TOrPatternTooMany")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (EVar "patLoc")) (EVar "ps"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EApp (EVar "orTooManyMsg") (EVar "n")) (EVar "orCandidateCap"))) (ELit LUnit)))))
(DTypeSig false "orCandidateCap" (TyCon "Int"))
(DFunDef false "orCandidateCap" () (ELit (LInt 256)))
(DTypeSig false "inferPatNode" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPatNode" ((PVar "env") (PCon "PLoc" (PVar "loc") (PVar "p"))) (EApp (EApp (EApp (EVar "inferPatAt") (EVar "env")) (EApp (EVar "Some") (EVar "loc"))) (EVar "p")))
(DFunDef false "inferPatNode" ((PVar "env") (PVar "p")) (EApp (EApp (EApp (EVar "inferPatAt") (EVar "env")) (EVar "None")) (EVar "p")))
(DTypeSig false "inferPatAt" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PVar" (PVar "x") (PVar "xloc") (PVar "bid"))) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EVar "v")) (EListLit))) (DoExpr (ETuple (EVar "v") (EListLit (ETuple (EVar "x") (EApp (EVar "monoScheme") (EVar "v"))))))))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PWild")) (ETuple (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EListLit)))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PLit" (PCon "LInt" (PVar "n")))) (EApp (EApp (EApp (EVar "inferIntLitPat") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "at")) (EVar "n")))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PLit" (PCon "LU64" (PVar "hi") (PVar "lo")))) (EApp (EApp (EApp (EApp (EVar "inferU64LitPat") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "at")) (EVar "hi")) (EVar "lo")))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PLit" (PCon "LI64" (PVar "hi") (PVar "lo")))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseBoxedLitPat") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LString "I64"))) (EApp (EApp (EVar "i64HalvesLiteral") (EVar "hi")) (EVar "lo"))) (EVar "at"))) (DoExpr (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "I64"))) (EListLit)))))
(DFunDef false "inferPatAt" ((PVar "_env") PWild (PCon "PLit" (PVar "l"))) (ETuple (EApp (EVar "litType") (EVar "l")) (EListLit)))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PCon" (PVar "name") (PVar "org") (PVar "pats"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferPatCon") (EVar "env")) (EVar "at")) (EVar "name")) (EVar "org")) (EVar "pats")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PTuple" (PVar "pats"))) (EApp (EApp (EVar "inferPatTuple") (EVar "env")) (EVar "pats")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "inferPatCons") (EVar "env")) (EVar "h")) (EVar "t")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PList" (PVar "pats"))) (EApp (EApp (EVar "inferPatList") (EVar "env")) (EVar "pats")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PAs" (PVar "x") (PVar "xloc") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EApp (EVar "inferPatAs") (EVar "env")) (EVar "x")) (EVar "xloc")) (EVar "bid")) (EVar "p")))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "inferPatRec") (EVar "env")) (EVar "at")) (EVar "name")) (EVar "org")) (EVar "fields")))
(DFunDef false "inferPatAt" ((PVar "env") (PVar "at") (PCon "PRng" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EApp (EVar "inferPatRng") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "at")) (EVar "lo")) (EVar "hi")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "POr" (PVar "alts"))) (EApp (EApp (EVar "inferOrPat") (EVar "env")) (EVar "alts")))
(DFunDef false "inferPatAt" ((PVar "env") PWild (PCon "PLoc" (PVar "loc") (PVar "p"))) (EApp (EApp (EApp (EVar "inferPatAt") (EVar "env")) (EApp (EVar "Some") (EVar "loc"))) (EVar "p")))
(DFunDef false "inferPatAt" ((PVar "_env") PWild (PCon "PAnn" PWild PWild)) (EApp (EVar "panic") (ELit (LString "typecheck: unsupported pattern"))))
(DTypeSig false "inferOrPat" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferOrPat" ((PVar "env") (PList)) (ETuple (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EListLit)))
(DFunDef false "inferOrPat" ((PVar "env") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false false (PVar "fr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "first"))) (DoExpr (ETuple (EApp (EVar "fst") (EVar "fr")) (EApp (EApp (EApp (EApp (EVar "inferOrAlts") (EVar "env")) (EVar "fr")) (ELit (LInt 2))) (EVar "rest"))))))
(DTypeSig false "inferOrAlts" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferOrAlts" ((PVar "env") (PTuple (PVar "scrutTy") (PVar "binds0")) (PVar "k0") (PVar "alts0")) (ELetGroup ((lgb "go" (clause (PWild (PVar "binds") (PList)) (EVar "binds")) (clause ((PVar "k") (PVar "binds") (PCons (PVar "alt") (PVar "rest"))) (EBlock (DoLet false false (PVar "ar") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "alt"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EVar "meetingAt") (EVar "env")) (EFieldAccess (EVar "env") "teDyn")) (EVar "alt")) (EVar "scrutTy"))) (EVar "scrutTy")) (EApp (EVar "fst") (EVar "ar")))) (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "patLoc") (EVar "alt"))) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "joinOrBinder") (EVar "at")) (EVar "k")) (EApp (EVar "snd") (EVar "ar")))) (EVar "binds"))) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "k0")) (EVar "binds0")) (EVar "alts0"))))
(DTypeSig false "joinOrBinder" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "joinOrBinder" ((PVar "env") (PVar "k") (PVar "binds") (PTuple (PVar "name") (PAs "scheme" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t1"))))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "binds")) (arm (PCon "None") () (ETuple (EVar "name") (EVar "scheme"))) (arm (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t2"))) () (EBlock (DoLet false false (PTuple (PVar "erred") (PVar "slot")) (EApp (EApp (EVar "erredDuring") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELam (PWild) (EApp (EApp (EApp (EVar "operandSlot") (EFieldAccess (EVar "env") "teDyn")) (EVar "t1")) (EVar "t2"))))) (DoExpr (EIf (EVar "erred") (EBlock (DoLet false false (PTuple (PVar "first") (PVar "other")) (EApp (EApp (EApp (EVar "mismatchSides") (EApp (EVar "typeScopeHere") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EApp (EVar "normalize") (EVar "t1"))) (EApp (EVar "normalize") (EVar "t2")))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TOrPatternBinderTypes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the alternatives of an or-pattern must bind `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at one type, but alternative 1 binds it as "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " and alternative "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "")))))) (ELit LUnit))) (DoExpr (ETuple (EVar "name") (EApp (EVar "monoScheme") (EVar "slot"))))))))
(DTypeSig false "inferPatRng" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Lit") (TyFun (TyCon "Lit") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))))
(DFunDef false "inferPatRng" ((PVar "mctx") (PVar "at") (PCon "LInt" (PVar "lo")) (PCon "LInt" (PVar "hi"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "parkIntLit") (EVar "mctx")) (EVar "at")) (EVar "a")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "parkIntLit") (EVar "mctx")) (EVar "at")) (EVar "a")) (EVar "hi"))) (DoExpr (ETuple (EVar "a") (EListLit)))))
(DFunDef false "inferPatRng" ((PVar "_mctx") PWild (PCon "LByte" PWild) (PCon "LByte" PWild)) (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "U8"))) (EListLit)))
(DFunDef false "inferPatRng" ((PVar "_mctx") PWild (PCon "LChar" PWild) (PCon "LChar" PWild)) (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "Char"))) (EListLit)))
(DFunDef false "inferPatRng" ((PVar "mctx") (PVar "at") (PVar "lo") (PVar "hi")) (EBlock (DoExpr (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type mismatch: ")) (EApp (EVar "$core.display") (EApp (EVar "ppMono") (EApp (EVar "litType") (EVar "lo"))))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EApp (EVar "ppMono") (EApp (EVar "litType") (EVar "hi"))))) (ELit (LString "")))) (EVar "None")) (EVar "None")) (EApp (EVar "TcClash") (EApp (EApp (EApp (EVar "Mismatched") (EApp (EVar "litType") (EVar "lo"))) (EApp (EVar "litType") (EVar "hi"))) (EVar "None")))))) (DoExpr (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "Int"))) (EListLit)))))
(DTypeSig false "inferPatRec" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "inferPatRec" ((PVar "env") (PVar "at") (PVar "name") (PVar "org") (PVar "fields")) (EMatch (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TUnknownRecord")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EVar "unknownRecordMsg") (EVar "name")))) (DoExpr (ETuple (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EApp (EApp (EVar "bindRecPatFieldsFresh") (EVar "env")) (EVar "fields")))))) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EApp (EApp (EVar "inferPatRecWith") (EApp (EApp (EVar "envAtIfSome") (EVar "at")) (EVar "env"))) (EVar "name")) (EVar "ri")) (EVar "fields")))))
(DTypeSig false "bindRecPatFieldsFresh" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "bindRecPatFieldsFresh" ((PVar "env") (PVar "fields")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "field")) (EApp (EApp (EApp (EVar "inferRecPatFieldWith") (EVar "env")) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "field")))) (EVar "fields")))
(DTypeSig false "inferPatRecWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))))
(DFunDef false "inferPatRecWith" ((PVar "env") (PVar "rname") (PVar "ri") (PVar "fields")) (EBlock (DoLet false false (PTuple (PVar "ir") (PVar "opened")) (EApp (EApp (EVar "instantiateRecordOpening") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "ri"))) (DoExpr (EApp (EApp (EVar "openExistentials") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "opened"))) (DoExpr (ETuple (EApp (EVar "fst") (EVar "ir")) (EApp (EApp (EApp (EApp (EVar "inferRecPatFields") (EVar "env")) (EVar "rname")) (EApp (EVar "snd") (EVar "ir"))) (EVar "fields"))))))
(DTypeSig false "inferRecPatFields" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferRecPatFields" ((PVar "env") (PVar "rname") (PVar "fieldTypes") (PVar "xs0")) (ELetGroup ((lgb "written" (clause () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PCon "RecPatField" (PVar "f") PWild PWild PWild)) (EVar "f"))) (EVar "xs0"))) (EVar "omEmpty")))) (lgb "types" (clause () (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "filterList") (ELam ((PVar "ft")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "ft"))) (EVar "written")))) (EVar "fieldTypes")))) (EVar "omEmpty")))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PAs "field" (PCon "RecPatField" (PVar "fname") (PVar "loc") PWild PWild)) (PVar "rest"))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "fname")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TRepeatedField")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "writtenLoc") (EVar "loc"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EApp (EVar "repeatedPatFieldMsg") (EVar "fname")) (EVar "rname"))) (ELit LUnit))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "inferRecPatField") (EVar "env")) (EVar "rname")) (EVar "types")) (EVar "field")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "fname")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "xs0"))))
(DTypeSig false "inferRecPatField" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Mono")) (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferRecPatField" ((PVar "env") (PVar "rname") (PVar "fieldTypes") (PAs "field" (PCon "RecPatField" (PVar "fname") (PVar "loc") PWild PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fname")) (EVar "fieldTypes")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TUnknownField")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "writtenLoc") (EVar "loc"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EApp (EVar "unknownFieldMsg") (EVar "fname")) (EVar "rname")))) (DoExpr (EApp (EApp (EApp (EVar "inferRecPatFieldWith") (EVar "env")) (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EVar "field"))))) (arm (PCon "Some" (PVar "ft")) () (EApp (EApp (EApp (EVar "inferRecPatFieldWith") (EVar "env")) (EVar "ft")) (EVar "field")))))
(DTypeSig false "inferRecPatFieldWith" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferRecPatFieldWith" ((PVar "env") (PVar "ft") (PCon "RecPatField" (PVar "fname") (PVar "loc") (PVar "bid") (PCon "None"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "fname")) (EApp (EVar "Some") (EVar "loc"))) (EVar "bid")) (EVar "ft")) (EListLit))) (DoExpr (EListLit (ETuple (EVar "fname") (EApp (EVar "monoScheme") (EVar "ft")))))))
(DFunDef false "inferRecPatFieldWith" ((PVar "env") (PVar "ft") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EBlock (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindPat") (EVar "env")) (EVar "p")) (EApp (EVar "fst") (EVar "pr"))) (EVar "ft"))) (DoExpr (EApp (EVar "snd") (EVar "pr")))))
(DTypeSig false "inferIntLitPat" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferIntLitPat" ((PVar "mctx") (PVar "at") (PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "parkIntLit") (EVar "mctx")) (EVar "at")) (EVar "a")) (EVar "n"))) (DoExpr (ETuple (EVar "a") (EListLit)))))
(DTypeSig false "parkIntLit" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "parkIntLit" ((PVar "mctx") (PVar "at") (PVar "a") (PVar "n")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitPending")) (EBinOp "::" (ETuple (EVar "a") (EVar "n") (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitPending") "value"))))
(DTypeSig true "takePatLits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "takePatLits" ((PVar "mctx") PWild) (EBlock (DoExpr (EApp (EApp (EVar "parkOpenedExistentials") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "saved") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitPending") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitPending")) (EListLit))) (DoExpr (EVar "saved"))))
(DTypeSig true "settlePatLits" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit")))))
(DFunDef false "settlePatLits" ((PVar "dyn") (PVar "at") (PVar "saved")) (EBlock (DoExpr (EApp (EApp (EVar "refuseOpenedExistentials") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "at"))) (DoExpr (EApp (EApp (EVar "settlePatLitsOnly") (EVar "dyn")) (EVar "saved")))))
(DTypeSig false "parkOpenedExistentials" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "parkOpenedExistentials" ((PVar "mctx") PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsStackRef")) (EBinOp "::" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsStackRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EListLit)))))
(DTypeSig true "takeOpenedExistentials" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "takeOpenedExistentials" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "opened") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EListLit))) (DoExpr (EVar "opened"))))
(DTypeSig false "refuseOpenedExistentials" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))
(DFunDef false "refuseOpenedExistentials" ((PVar "mctx") (PVar "at")) (EBlock (DoLet false false (PVar "opened") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef") "value")) (DoExpr (EMatch (EVar "opened") (arm (PList) () (ELit LUnit)) (arm (PCons (PVar "cell") PWild) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityExistentialScope")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EVar "existentialScopeMsg") (EApp (EVar "authvarName") (EVar "cell"))))))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsStackRef") "value") (arm (PCons (PVar "outer") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EVar "outer"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsStackRef")) (EVar "rest"))))) (arm (PList) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedExistentialsRef")) (EListLit)))))))
(DTypeSig false "settlePatLitsOnly" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "settlePatLitsOnly" ((PVar "dyn") (PVar "saved")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "settlePatLitsGo") (EVar "dyn")) (EVar "False")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitPending") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitPending")) (EVar "saved")))))
(DTypeSig false "settlePatLitsGo" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit")))))
(DFunDef false "settlePatLitsGo" ((PVar "dyn") (PVar "final") (PVar "xs0")) (ELetGroup ((lgb "here" (clause ((PVar "loc")) (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (ERecordUpdate (EVar "dyn") ((fa "dcDo" (EVar "None"))))))) (lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "a") (PVar "n") (PVar "loc")) (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isTaggedFixedHead") (EVar "tag")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "numlitRanges")) (EBinOp "::" (ETuple (EVar "a") (EVar "n") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "numlitRanges") "value")))) (arm (PCon "TCon" (PVar "tag") PWild) ((GBool (EApp (EVar "isBoxed64Head") (EVar "tag")))) (EApp (EApp (EApp (EApp (EVar "refuseBoxedLitPat") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "tag")) (EApp (EVar "intToString") (EVar "n"))) (EVar "loc"))) (arm (PCon "TVar" PWild) () (EIf (EVar "final") (EApp (EApp (EApp (EVar "unifyIn") (EApp (EVar "here") (EVar "loc"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitDeferred")) (EBinOp "::" (ETuple (EVar "a") (EVar "n") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitDeferred") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitOpen")) (EBinOp "::" (EVar "a") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "patLitOpen") "value"))))))) (arm PWild () (EApp (EApp (EApp (EVar "unifyIn") (EApp (EVar "here") (EVar "loc"))) (EApp (EVar "tconBuiltin") (ELit (LString "Int")))) (EVar "a"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "settleDeferredPatLits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "settleDeferredPatLits" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "deferred") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitDeferred") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitDeferred")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "patLitOpen")) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "settlePatLitsGo") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "True")) (EVar "deferred")))))
(DTypeSig false "refuseBoxedLitPat" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "refuseBoxedLitPat" ((PVar "mctx") (PVar "tag") (PVar "lit") (PVar "loc")) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TTypeMismatch")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EVar "boxedLitPatMsg") (EVar "tag")) (EVar "lit"))) (EApp (EVar "Some") (EApp (EVar "boxedLitPatHelp") (EVar "lit")))) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig false "inferU64LitPat" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))))
(DFunDef false "inferU64LitPat" ((PVar "mctx") (PVar "at") (PVar "hi") (PVar "lo")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseBoxedLitPat") (EVar "mctx")) (ELit (LString "U64"))) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo")))) (EVar "at"))) (DoExpr (ETuple (EApp (EVar "tconBuiltin") (ELit (LString "U64"))) (EListLit)))))
(DTypeSig false "inferPatCon" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "inferPatCon" ((PVar "env") (PVar "at") (PVar "name") (PVar "org") (PVar "pats")) (EMatch (EApp (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "org")) (EVar "name")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "TUnknownCtor")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))) (EApp (EVar "unknownCtorMsg") (EVar "name")))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "pats"))) (DoExpr (ETuple (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit)) (EApp (EVar "snd") (EVar "pr")))))) (arm (PCon "Some" (PVar "scheme")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferPatConWith") (EVar "env")) (EVar "at")) (EVar "name")) (EVar "scheme")) (EVar "pats")))))
(DTypeSig false "inferPatConWith" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "inferPatConWith" ((PVar "env") (PVar "at") (PVar "name") (PVar "scheme") (PVar "pats")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "ctorType") (EApp (EApp (EVar "instantiateCtorPattern") (EVar "mctx")) (EVar "scheme"))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "pats"))) (DoLet false false (PTuple (PVar "takes") (PVar "got")) (ETuple (EApp (EVar "funArity") (EVar "ctorType")) (EApp (EMethodRef "length") (EVar "pats")))) (DoExpr (EIf (EBinOp "/=" (EVar "takes") (EVar "got")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TPatternArity")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EApp (EVar "patternArityMsg") (EVar "name")) (EVar "takes")) (EVar "got")))) (DoExpr (ETuple (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EVar "snd") (EVar "pr"))))) (EBlock (DoLet false false (PVar "resultVar") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EVar "meetingFields") (EVar "env")) (EVar "at")) (EVar "pats")) (EVar "ctorType"))) (EVar "ctorType")) (EApp (EApp (EVar "foldrFun") (EApp (EVar "fst") (EVar "pr"))) (EVar "resultVar")))) (DoExpr (ETuple (EVar "resultVar") (EApp (EVar "snd") (EVar "pr")))))))))
(DTypeSig false "inferPatsNode" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPatsNode" ((PVar "_env") (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "inferPatsNode" ((PVar "env") (PCons (PVar "p") (PVar "ps"))) (EBlock (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "p"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "ps"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "fst") (EVar "pr")) (EApp (EVar "fst") (EVar "rest"))) (EBinOp "++" (EApp (EVar "snd") (EVar "pr")) (EApp (EVar "snd") (EVar "rest")))))))
(DTypeSig false "inferPatTuple" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPatTuple" ((PVar "env") (PVar "pats")) (EBlock (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "pats"))) (DoExpr (ETuple (EApp (EVar "tupleMono") (EApp (EVar "fst") (EVar "pr"))) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "inferPatCons" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))
(DFunDef false "inferPatCons" ((PVar "env") (PVar "h") (PVar "t")) (EBlock (DoLet false false (PVar "hr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "h"))) (DoLet false false (PVar "tr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "t"))) (DoLet false false (PVar "listTy") (EApp (EVar "listOf") (EApp (EVar "fst") (EVar "hr")))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EVar "meetingAt") (EVar "env")) (EFieldAccess (EVar "env") "teDyn")) (EVar "t")) (EVar "listTy"))) (EApp (EVar "fst") (EVar "tr"))) (EVar "listTy"))) (DoExpr (ETuple (EVar "listTy") (EBinOp "++" (EApp (EVar "snd") (EVar "hr")) (EApp (EVar "snd") (EVar "tr")))))))
(DTypeSig false "inferPatList" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "inferPatList" ((PVar "env") (PVar "pats")) (EBlock (DoLet false false (PVar "elem") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatsNode") (EVar "env")) (EVar "pats"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "p") (PVar "t"))) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EApp (EApp (EApp (EVar "meetingAt") (EVar "env")) (EFieldAccess (EVar "env") "teDyn")) (EVar "p")) (EDictApp "elem"))) (EDictApp "elem")) (EVar "t")))) (EApp (EApp (EVar "zipL") (EVar "pats")) (EApp (EVar "fst") (EVar "pr"))))) (DoExpr (ETuple (EApp (EVar "listOf") (EDictApp "elem")) (EApp (EVar "snd") (EVar "pr"))))))
(DTypeSig false "inferPatAs" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderId") (TyFun (TyCon "Pat") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))))))
(DFunDef false "inferPatAs" ((PVar "env") (PVar "x") (PVar "xloc") (PVar "bid") (PVar "p")) (EBlock (DoLet false false (PVar "pr") (EApp (EApp (EVar "inferPatNode") (EVar "env")) (EVar "p"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EApp (EVar "Some") (EVar "xloc"))) (EVar "bid")) (EApp (EVar "fst") (EVar "pr"))) (EListLit))) (DoExpr (ETuple (EApp (EVar "fst") (EVar "pr")) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "monoScheme") (EApp (EVar "fst") (EVar "pr")))) (EApp (EVar "snd") (EVar "pr")))))))
(DTypeSig true "extendPatVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv")))))
(DFunDef false "extendPatVars" ((PVar "env") (PVar "pats") (PVar "binders")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "builtBy")) (EApp (EApp (EVar "extendLocalVars") (EVar "env")) (EVar "binders"))) (EApp (EApp (EVar "ctorBoundAll") (EVar "pats")) (EListLit))))
(DTypeSig false "ctorBoundAll" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CtorBound")) (TyApp (TyCon "List") (TyCon "CtorBound")))))
(DFunDef false "ctorBoundAll" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ctorBoundAll" ((PCons (PVar "p") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EApp (EApp (EVar "ctorBoundAll") (EVar "rest")) (EVar "acc"))))
(DTypeAlias false "CtorBound" () (TyTuple (TyCon "String") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))
(DTypeSig false "ctorBoundOnto" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CtorBound")) (TyApp (TyCon "List") (TyCon "CtorBound")))))
(DFunDef false "ctorBoundOnto" ((PCon "PAs" (PVar "x") PWild (PVar "binder") (PVar "p")) (PVar "acc")) (EMatch (EApp (EVar "headCtor") (EVar "p")) (arm (PCon "Some" (PVar "ctor")) () (EBinOp "::" (ETuple (EVar "x") (ETuple (EVar "binder") (EVar "ctor"))) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EVar "acc")))))
(DFunDef false "ctorBoundOnto" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps"))) (PVar "acc")) (EApp (EApp (EVar "ctorBoundAll") (EVar "ps")) (EVar "acc")))
(DFunDef false "ctorBoundOnto" ((PCon "PCons" (PVar "h") (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "h")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "t")) (EVar "acc"))))
(DFunDef false "ctorBoundOnto" ((PCon "PRec" PWild PWild (PVar "fields") PWild) (PVar "acc")) (EApp (EApp (EVar "ctorBoundFields") (EVar "fields")) (EVar "acc")))
(DFunDef false "ctorBoundOnto" ((PCon "POr" (PList)) (PVar "acc")) (EVar "acc"))
(DFunDef false "ctorBoundOnto" ((PCon "POr" (PCons (PVar "p") (PVar "rest"))) (PVar "acc")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "map") (ELam ((PVar "alt")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "alt")) (EListLit)))) (EVar "rest"))) (DoLet false true (PVar "same") (ELam ((PVar "x")) (ELam ((PVar "ctor")) (ELam ((PTuple (PVar "y") (PTuple PWild (PVar "other")))) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EVar "ctor") (EVar "other"))))))) (DoLet false true (PVar "agreed") (ELam ((PTuple (PVar "x") (PTuple PWild (PVar "ctor")))) (EApp (EApp (EVar "allList") (EApp (EVar "anyList") (EApp (EApp (EVar "same") (EVar "x")) (EVar "ctor")))) (EVar "others")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filterList") (EVar "agreed")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EListLit))) (EVar "acc")))))
(DFunDef false "ctorBoundOnto" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p"))) (PVar "acc")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EVar "acc")))
(DFunDef false "ctorBoundOnto" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "ctorBoundFields" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyCon "CtorBound")) (TyApp (TyCon "List") (TyCon "CtorBound")))))
(DFunDef false "ctorBoundFields" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ctorBoundFields" ((PCons (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p"))) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ctorBoundOnto") (EVar "p")) (EApp (EApp (EVar "ctorBoundFields") (EVar "rest")) (EVar "acc"))))
(DFunDef false "ctorBoundFields" ((PCons (PCon "RecPatField" PWild PWild PWild (PCon "None")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ctorBoundFields") (EVar "rest")) (EVar "acc")))
(DTypeSig false "headCtor" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "headCtor" ((POr (PCon "PCon" (PVar "name") (PVar "origin") PWild) (PCon "PRec" (PVar "name") (PVar "origin") PWild PWild))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "name")))
(DFunDef false "headCtor" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "headCtor") (EVar "p")))
(DFunDef false "headCtor" ((PCon "POr" (PCons (PVar "p") (PVar "rest")))) (EMatch (EApp (EVar "headCtor") (EVar "p")) (arm (PCon "Some" (PVar "ctor")) ((GBool (EApp (EApp (EVar "allList") (ELam ((PVar "alt")) (EBinOp "==" (EApp (EVar "headCtor") (EVar "alt")) (EApp (EVar "Some") (EVar "ctor"))))) (EVar "rest")))) (EApp (EVar "Some") (EVar "ctor"))) (arm PWild () (EVar "None"))))
(DFunDef false "headCtor" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList)))) (EVar "None"))
(DFunDef false "headCtor" ((POr (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild))) (EVar "None"))
(DTypeSig true "patOpensExistentials" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PCon" (PVar "name") (PVar "org") (PVar "pats"))) (EBinOp "||" (EApp (EApp (EVar "ctorHasExistentials") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "org")) (EVar "name"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patOpensExistentials") (EVar "env"))) (EVar "pats"))))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") PWild)) (EBinOp "||" (EApp (EApp (EVar "recordHasExistentials") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EApp (EApp (EApp (EVar "lookupHeadRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "org"))) (EApp (EApp (EVar "anyList") (EApp (EVar "recPatFieldOpens") (EVar "env"))) (EVar "fields"))))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PTuple" (PVar "pats"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patOpensExistentials") (EVar "env"))) (EVar "pats")))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PList" (PVar "pats"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patOpensExistentials") (EVar "env"))) (EVar "pats")))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "h")) (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "t"))))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "p")))
(DFunDef false "patOpensExistentials" ((PVar "env") (PCon "POr" (PVar "alts"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patOpensExistentials") (EVar "env"))) (EVar "alts")))
(DFunDef false "patOpensExistentials" ((PVar "env") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "p")))
(DFunDef false "patOpensExistentials" ((PVar "_env") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "False"))
(DTypeSig false "recPatFieldOpens" (TyFun (TyCon "TcEnv") (TyFun (TyCon "RecPatField") (TyCon "Bool"))))
(DFunDef false "recPatFieldOpens" ((PVar "env") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EVar "patOpensExistentials") (EVar "env")) (EVar "p")))
(DFunDef false "recPatFieldOpens" ((PVar "_env") PWild) (EVar "False"))
(DTypeSig false "ctorHasExistentials" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Scheme")) (TyCon "Bool"))))
(DFunDef false "ctorHasExistentials" ((PVar "gctx") (PCon "Some" (PCon "Forall" PWild PWild (PVar "avars") PWild PWild PWild))) (EApp (EApp (EVar "anyExistential") (EVar "gctx")) (EVar "avars")))
(DFunDef false "ctorHasExistentials" ((PVar "_gctx") (PCon "None")) (EVar "False"))
(DTypeSig false "recordHasExistentials" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "RecordInfo")) (TyCon "Bool"))))
(DFunDef false "recordHasExistentials" ((PVar "gctx") (PCon "Some" (PCon "RecordInfo" PWild (PVar "authIds") PWild PWild PWild))) (EApp (EApp (EVar "anyExistential") (EVar "gctx")) (EVar "authIds")))
(DFunDef false "recordHasExistentials" ((PVar "_gctx") (PCon "None")) (EVar "False"))
(DTypeSig false "anyExistential" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "anyExistential" ((PVar "gctx") (PVar "ids")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "ctorExistentialsRef") "value")))) (EVar "ids")))
(DTypeSig true "openExistentialScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "ExistentialScope"))))
(DFunDef false "openExistentialScope" ((PVar "_mctx") (PList)) (EApp (EApp (EVar "ExistentialScope") (EListLit)) (ELit (LInt 0))))
(DFunDef false "openExistentialScope" ((PVar "mctx") (PVar "opened")) (EBlock (DoExpr (EApp (EApp (EVar "enterLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "raiseAuthvarLevel") (EVar "level"))) (EVar "opened"))) (DoExpr (EApp (EApp (EVar "ExistentialScope") (EVar "opened")) (EVar "level")))))
(DTypeSig true "closeExistentialScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ExistentialScope") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "closeExistentialScope" ((PVar "_mctx") (PCon "ExistentialScope" (PList) PWild) PWild PWild) (ELit LUnit))
(DFunDef false "closeExistentialScope" ((PVar "mctx") (PCon "ExistentialScope" (PVar "opened") (PVar "level")) (PVar "t") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EVar "exitLevel") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "inValue") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "Map.empty"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EIf (EBinOp "||" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "inValue")) (EBinOp "<" (EApp (EVar "authvarLevel") (EVar "cell")) (EVar "level"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef") "value")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityEscape")) (EVar "loc")) (EApp (EVar "existentialEscapeMsg") (EApp (EVar "authvarName") (EVar "cell")))))) (EApp (EApp (EVar "raiseAuthvarLevel") (EApp (EVar "closedLevel") (EVar "level"))) (EVar "cell"))))) (EVar "opened"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "inValue")))) (EVar "opened"))) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "t")) (ELit LUnit)))))
(DTypeSig false "instantiateRecordOpening" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RecordInfo") (TyTuple (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "instantiateRecordOpening" ((PVar "mctx") (PCon "RecordInfo" (PVar "paramIds") (PVar "authIds") (PVar "result") (PVar "fields") PWild)) (EBlock (DoLet false false (PVar "subst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "paramIds"))) (DoLet false false (PVar "esub") (EApp (EApp (EVar "freshRecordRows") (EVar "mctx")) (EVar "result"))) (DoLet false false (PTuple (PVar "asub") (PVar "opened")) (EApp (EApp (EApp (EVar "freshAuthSubstOpeningIn") (EVar "mctx")) (EVar "authIds")) (EApp (EApp (EApp (EVar "recordAuthCells") (EVar "authIds")) (EVar "result")) (EVar "fields")))) (DoExpr (ETuple (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "result")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substField") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "subst")) (EVar "esub")) (EVar "asub"))) (EVar "fields"))) (EVar "opened")))))
(DTypeSig false "substField" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyFun (TyTuple (TyCon "String") (TyCon "Mono")) (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "substField" ((PVar "gctx") (PVar "subst") (PVar "esub") (PVar "asub") (PTuple (PVar "fn") (PVar "fm"))) (ETuple (EVar "fn") (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "subst")) (EVar "esub")) (EVar "asub")) (EVar "fm"))))
(DTypeSig true "recordLetBindType" (TyFun (TyCon "GraphCtx") (TyFun (TyTuple (TyCon "LetBind") (TyTuple (TyCon "String") (TyCon "BindingSummary"))) (TyCon "Unit"))))
(DFunDef false "recordLetBindType" ((PVar "gctx") (PTuple (PCon "LetBind" (PVar "name") PWild PWild (PVar "bid")) (PTuple PWild (PVar "summary")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordBinderType") (EVar "gctx")) (EVar "bid")) (EVar "name")) (EFieldAccess (EVar "summary") "bsValue")) (EApp (EVar "Some") (EFieldAccess (EVar "summary") "bsArity"))) (EVar "False")))
