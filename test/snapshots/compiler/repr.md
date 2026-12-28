# META
source_lines=1063
stages=DESUGAR,MARK
# SOURCE
-- The type REPRESENTATION of the typechecker and its renderers: the monotype
-- (`Mono`, union-find `Tyvar`s), binding schemes (`Scheme`), the interface identity `IfaceRef`
-- and the vector obligation `VecObl` — and every pretty-printer over them
-- (`ppMono`, `ppScheme`, `ppTy`, …) plus `normalize`, the union-find dereference.
--
-- What lives here reads NO typechecker state cell — nothing in this module touches
-- a `ModuleCtx` or a `GraphCtx` — and is closed under its own
-- references.  That is the criterion for a file of its own rather than a region of
-- `typecheck.mdk` (#2586); the two context readers that DO read state, which consult
-- the scheme-obligation tables, live with it: `ownContext` in `typecheck.mdk` and
-- `seedRows` in `tc_module.mdk`.
--
-- Effect domains and rows have their own owners. Import those representations
-- directly from effect_domain/effect_rows rather than through this module.

import types.effect_domain.{Param(..), orderKey}
import types.effect_authority.{
  AuthBinder(..), Authority(..), Authvar(..), authvarBinder, authvarId,
  authvarName, authDomainTop, authHasVars, authNorm, authIsTop, authHolds,
  authRetag, authSubN, renderAuthorityWith, renderQualifierWith
}
import types.effect_rows.{
  renderAtoms,
  renderAtomsWith,
  Atom(..),
  effrowNorm,
  rowFlat,
  effvarId,
  isJoinCell,
  EffRow(..),
  Effvar(..),
}
import frontend.ast.{
  Ty(..), Constraint(..), TyConOrigin(..), EffAtomTy(..), effAtomSurface,
  binderDomainSurface, qualifierSource, authTermsSurface, sameTyConHead
}
import string.{startsWith, stripPrefix}
import map as IdMap
import map.{Map}
import support.util.{
  anyList, listLen, filterList, isEmptyL, joinWith, sortUniqS, escStr
}

-- ── monotypes & schemes ───────────────────────────────────────────────────
public export data Mono =
  | TVar (Ref Tyvar)
  | TCon String TyConOrigin
  -- The GOAL-SIDE dispatch head, and the second field is #1110's module identity
  -- for it (DICT-SEMANTICS §8 I4's `(originModule, name)`).  Same three
  -- inhabitants as `Ty.TyCon`'s `tyConOrigin` and the four decl-layer carriers,
  -- for the reason `frontend/ast.mdk` gives at the type: the layers name the SAME
  -- fact, and a parallel ADT would buy a conversion at every seam relating a
  -- declaration to a head that spells it.
  --
  -- THIS FIELD IS READ, AND IT DECIDES ACCEPTANCE (#1111 Stage A-2 unit
  -- A-2.10).  It said "CARRIER ONLY — NOTHING READS IT YET, and no answer
  -- changes" until A-2.2b, then "IT IS READ, AND STILL NO ANSWER CHANGES" until
  -- this unit.  The first was already FALSE on `main` when it was written
  -- (`headTyconMono` read the field from A-2.2 onward), and a reviewer traced a
  -- shipped S0 to someone believing it — the retained `hd == Some hk` guard in
  -- the impl-existence head walk, which compared an origin-carrying impl head against a
  -- frequently-origin-less goal head inside a bucket keyed by spelling, and so
  -- answered `False` wherever they differed.  The lesson survives both
  -- corrections and is worth more than either: a "nothing reads this" / "no
  -- answer changes" claim is a NEGATIVE ABOUT THE WHOLE FILE, it expires the
  -- moment any unit adds a reader, and no gate notices.
  --
  -- WHAT IS TRUE NOW, in the two halves A-2.2b separated (they are INDEPENDENT
  -- facts and collapsing them is what the wording above kept getting wrong):
  --
  --   * THE COMPARISONS READ IT AND ACCEPTANCE MOVED.  The six "are these the
  --     same type?" tests — `unifyN`, `cohGoR`, `cohStep`, `cohEqR`,
  --     `matchStep`, `monoSameGiven` — all read the field, all through the
  --     single seam `sameTyConHead` (`frontend/ast.mdk`), whose doc-comment owns
  --     the absent-origin rule and its derivation.  Two modules' same-named
  --     types no longer unify (#1208, #1209).
  --   * The dispatch key reads it too, through its module (#1397).
  --     `headTyconMono`'s `TCon n o` arm hands `o` to `headKeyOfCon`, and every
  --     consumer of that `HeadKey` renders it with `headKeyTag`
  --     (`route_key.typeTagOf`): a prelude type keeps its bare spelling, any
  --     other type is `<module id>.<name>`.  That word is the bucket key
  --     (`dispHeadTab`) and the emitted route word, and eval and the core IR's
  --     constructor-to-type table spell a value's type the same way.  The word
  --     is injective over type identities; a backend escapes it into a symbol
  --     with `injectiveIdent`, never the many-to-one `sanitizeId`.
  --
  -- SO A LEDGERED RETEST IS STILL NOT AN IDENTITY COMPARISON, AND PROMOTING
  -- ONE AS A TIDY-UP STILL CHANGES ACCEPTANCE — that is exactly what A-2.2b did
  -- three times before review caught it, and A-2.10 narrowing the COMPARISONS
  -- does not license it on the DISPATCH side.  Derive the reader set rather than
  -- trusting this prose; the grep finds a reader whatever it is called:
  --
  --     grep -n TCon compiler/types/typecheck.mdk \
  --       | grep -vE '^[0-9]+:[[:space:]]*--' | grep -vE 'TCon [^ )]+ _'
  --
  -- THE CONSTRUCTOR IS NEVER APPLIED OUTSIDE THE FOUR MINTS BELOW
  -- (`tconBuiltin` / `tconTupleHead` / `tconFrom` / `tconUnresolved`), and that is
  -- the property this widening rests on rather than "every construction site is
  -- individually right".  There is no stamping pass at this layer and no
  -- first-write immunity rule to lean on — `stampTyHead`'s filter protects the
  -- `Ty` layer only — so identity has to be correct AT CONSTRUCTION.  Funnelling
  -- every construction through four one-line helpers makes that four decisions,
  -- each named after the identity class it claims, and
  -- `test/typecheck_compiler_source.sh` pins the set.  Everything else that
  -- mentions `TCon` in this file is a PATTERN — most with `_` in the origin
  -- slot, and (since A-2.10) a set of them that BIND it.  The ratchet's own
  -- remedy predicted exactly that ("a pattern that legitimately BINDS the origin
  -- is the expected first false positive; list it, and the list stays the
  -- audit"), so THE BINDING SET IS ENUMERATED THERE AND THE ENUMERATION IS THE
  -- AUDIT.  Derive it, do not read it here:
  --
  --   sh test/typecheck_compiler_source.sh   # prints "N Mono.TCon mint(s) +
  --                                          # M origin-binding pattern(s)"
  --   grep -n 'mono_tcon_allowed' -A20 test/typecheck_compiler_source.sh
  --
  -- THIS PARAGRAPH SAID "SEVEN that BIND it: `headTyconMono` plus the six
  -- comparisons above" AND WAS WRONG BY ONE ON ITS FIRST DAY — it omitted
  -- `firstIdConflict` (the diagnostic-side reader that pairs the two conflicting
  -- identities so `Type mismatch: T vs T` can name both modules), which binds
  -- BOTH origins.  A count of the binding sites is an encoded fact with no
  -- derivation, and the number of PATTERN LINES is not even the number of
  -- FUNCTIONS (`cohStep` and `monoSameGiven` contribute two lines each), so the
  -- reader has to pick which is meant.  Do not re-describe this population with a
  -- rule of thumb — `_`-shaped or numeric.
  --
  -- Nothing rebuilds one from its name.  `substMono` (reached
  -- from `instantiate`, i.e. every use of every imported binding) return the
  -- matched node, never a rebuilt `TCon n => TCon n`, so preservation is
  -- structural rather than a per-site promise — and one allocation per head per
  -- instantiation goes away with it.  `unifyN`'s mismatch arms likewise hand
  -- `typeMismatch` the node they matched.
  | TRigid String
  -- A RIGID type variable: a head fabricated from a type-PARAMETER name, not
  -- from any declaration.  It has exactly two producers — `fromAstTypeE`'s
  -- `TyVar` fallback and `paramMonoOf` — and both mint it from a name the
  -- parser already routed through `TIdent` (`parseTyAtom`,
  -- `compiler/frontend/parser.mdk:2049`).
  --
  -- THE NAMING RULE, STATED CORRECTLY — it is the safety argument for every
  -- consumer that does NOT carry a `TRigid` arm, so getting it wrong silently
  -- changes answers:
  --   * a RIGID name never starts with an UPPERCASE letter.  It is not
  --     necessarily lowercase: `scanAt` (`frontend/lex_scan.mdk`) is
  --     `isLower … || … == '_'`, so `_k`/`_v`/`_a` (synthesized by
  --     `frontend/desugar.mdk:964,967`), `_` (`frontend/parser.mdk:2720`) and
  --     `__tuple2__` are all legal rigid spellings.
  --   * a REAL head is uppercase-initial, OR one of the reserved `__tupleN__`
  --     builtin tags (`tupleCtorTyName`, `frontend/parser.mdk:2137`;
  --     `tupleHeadTagTc` below).
  -- So the two populations are disjoint on the UPPERCASE test alone, and they
  -- DO collide on `__tupleN__` — which is why `tupleSpine` and `matchStep` each
  -- carry an explicit answer-preserving `TRigid` arm rather than relying on a
  -- wildcard.  An earlier version of this comment claimed "rigid = lowercase,
  -- real = uppercase"; both halves are false at the edges and the claim is what
  -- let the `matchStep` case through review.  DICT-SEMANTICS §8 I6.2(b) tracks
  -- the `__tupleN__` forgery as OWED-#1110.
  --
  -- WHY IT IS ITS OWN CONSTRUCTOR (#1110, DICT-SEMANTICS §8 I6.1 ∧ I6.3):
  -- a rigid variable must carry NO module identity, a real head MUST carry
  -- one.  While both lived in `TCon String` that field could not be added at
  -- all.  This split is the carrier step only — every arm below reproduces
  -- the answer the shared `TCon` gave, byte for byte.  The field has since
  -- landed on `TCon` (above); `TRigid` deliberately did NOT grow one, which is
  -- the I6.1 half — "a rigid carries no identity" is now unrepresentable-wrong
  -- rather than merely unwritten.
  --
  -- It does NOT yet satisfy I6.1: a rigid is still usable as a dispatch
  -- key wherever `headTyconMono`/`headTyconNameMono` hand one out (both keep an
  -- explicit answer-preserving `TRigid` arm, deliberately).  The gain is that
  -- the violation is now GREPPABLE — `grep -nw TRigid` — instead of invisible
  -- inside `TCon`.  Eliminating it is the follow-on step, not this one.
  | TApp Mono Mono
  | TFun Mono EffRow Mono
  -- arg -> <effect row> result
  | TEff EffRow
  -- A qualified value type `τ @q`: the value's domain-directed abstraction is
  -- bounded by the authority `q`.  Introduced by a signature's named argument
  -- (`(path : String)` elaborates its domain to `String @κ`) or an explicit
  -- `@p`; forgotten safely toward the plain type, never invented from one.
  -- Erases before any runtime layout.
  | TQual Mono Authority
  -- An authority occupying an `Authority`-kinded type-CONSTRUCTOR ARGUMENT
  -- slot (`Handle κ`, `Handle "config/*"`): the twin of `TEff` for the third
  -- variable sort.  Produced only by kind-directed elaboration at such a
  -- slot; invariant under unification (§6.4); erases before runtime layout.
  | TAuth Authority

-- An effect row occupying a type-CONSTRUCTOR ARGUMENT slot, for a data type
-- with an effect-row parameter (`data Async e a = … <e> …`).  Produced ONLY
-- by kind-directed elaboration at a Row-kinded param position; consumed only
-- by unifyN's TApp~TApp recursion.  Never appears in code lacking an
-- effect-poly data type, so its addition is purely additive.

public export data Tyvar =
  | Unbound Int Int  -- Unbound id level | Link
  | Link Mono

-- ── the FOUR mints of `Mono.TCon` (#1110) ─────────────────────────────────
-- These four one-line bodies are the ONLY applications of the `TCon`
-- constructor in this file; `test/typecheck_compiler_source.sh` pins that set,
-- and `Mono`'s own comment says why the property is worth buying.  Each name
-- states the identity class it claims, so a reviewer grades a CALL rather than
-- re-deriving what a bare third argument meant.

-- forall <quantified tyvar ids> <quantified effvar ids> <quantified authvar ids>
-- <residual authority obligations>. mono
-- A generalized term binding: type, row and authority binders scope over BOTH
-- the value and its forcing effect and are instantiated together under one
-- substitution. Strict locals, constructors and functions have an empty
-- forcing row; lazy top-level initializers retain their evaluation row.
public export data Scheme =
  Forall (List Int) (List Int) (List Int) (List AuthResidual) EffRow Mono

-- An obligation `arLower ⊑ arUpper` a generalized binding keeps between its
-- own quantified authorities and constants (EFFECTS-SEMANTICS §6, `C ⇒ τ`).
-- It is instantiated with the scheme's one substitution and re-emitted as an
-- obligation of the scope that uses the binding.
public export data AuthResidual = AuthResidual {
  arLower : Authority,
  arUpper : Authority,
  -- one half of an index equality (reported as an index mismatch)
  arExact : Bool,
}

-- The unified obligation record.  `pred.args` is the
-- ALREADY-PROJECTED dispatch/argument vector — exactly the call channel's existing
-- shape (contrast the impl channel's un-projected method type, out of scope this
-- increment).  `originId` is the #837 binding id of the binding this obligation was
-- DEFERRED BY (0 = anchorless/local/cross-module, mirroring incr1's id-0 fallback);
-- populated now so a later increment does not re-key every record (#838 §2.2).
-- `prov` is documentary in I1 — the checker below does not yet branch on it (that is
-- I2's uniform-deferral work); it is carried now so I2 does not need a second
-- migration to add it.
-- ── P1 (#1446): THE INTERFACE HALF OF AN OBLIGATION IS AN IDENTITY, NOT A NAME ──
-- DICT-SEMANTICS §8 I4: a class is a `(module, name)` pair.  `Predicate.iface` used
-- to be a bare `String`, so the whole entailment/obligation channel could not tell
-- two same-spelled interfaces from different modules apart — an imported, unrelated
-- `Sizer` silently satisfied a locally-declared `Sizer` constraint (#1438: `check`
-- clean, `run` panics, the built binary segfaults at 139).
--
-- `irOrigin` is the `TyConOrigin` of the DECLARATION this occurrence denotes, read
-- off whichever carrier the site already has (`Constraint.constraintOrigin`,
-- `Require.requireOrigin`, `DInterface.ifaceOrigin` via `methodEntryHere`,
-- `DImpl.implOrigin`).  `irName` is kept ALONGSIDE it, not derived from it: every
-- diagnostic in this channel prints the spelling, and `concreteReqMatchByIface`
-- still asks the SPELLING-keyed `KeyBuckets` registry a route-word question that
-- must NOT become an identity question (the closed S0 #1277 — see
-- `dispHeadTab`).  One value carrying both halves is what keeps those two questions
-- from drifting apart.
--
-- `OriginUnresolved` IS A LEGAL INHABITANT AND MUST STAY ONE.  A flat user
-- module's own interface is unstamped on BOTH sides (its `interface` decl and its
-- `impl` alike), so it keys `TkBare`/`TkBare` symmetrically and is unaffected by the
-- re-key — that symmetry is why this change is not a mass false-reject.  A TOTAL
-- identity would require #1115 (E-1) to land first, and `stampTyHead`'s immunity
-- rule makes an invented one PERMANENT.  `tabKeyOf`'s `None => TkBare` arm and
-- `tabKeyEq`'s refusal to equate `TkBare` with `TkIdent` are the representation
-- built for exactly this.
public export data IfaceRef = IfaceRef {
  irName : String,  -- the SPELLING; still needed for diagnostics and for the spelling-keyed KeyBuckets question
  irOrigin : TyConOrigin,  -- the I4 identity of the declaration this occurrence denotes
}

-- U1b (#1482): ONE vector obligation — one interface OCCURRENCE (identity-carrying,
-- identity-carrying) applied to one vector of scheme-quantified tyvar ids.  This is the payload
-- of `schemeObligationsRef` and of its three cross-module mirrors.
--
-- The point of the record is not ergonomics.  Before it, this payload was
-- `(String, List Int)` — the SAME shape as the function-constraints table's `(fn name, slot ids)`
-- entries, 58 lines of the file apart, with nothing but a convention keeping the two
-- meanings from being passed to each other's readers.  Widening the interface half to
-- `IfaceRef` removes M1 from that shape, which leaves the fn-name meaning as its only
-- inhabitant: a cross-family mixup is now an ordinary type error in the compiler's own
-- typechecker, defended by `make check-self` / `typecheck_compiler_source.sh` rather
-- than by care.  The widening IS the disambiguation.
--
-- #1161 (S-obligation-nary-payload): [voArgs] is the predicate's WHOLE argument
-- vector as monos, at the recording site's instantiation — the `Predicate.args`
-- shape, carried here so a predicate with a GROUND argument (`Ix a Bool =>`)
-- survives the channel at all.  `[]` means "no vector was recoverable", exactly
-- the convention the slot channel's `PSArgsUnknown` uses, and
-- it reproduces the pre-widening ids-only behaviour byte for byte.
--
-- [voIds] cannot be derived from it.  One
-- producer has only an id (it lifts a `CSlot`, whose payload is `csId : Int`), and a
-- `Mono` is a `Ref Tyvar` that cannot be minted from an id.  [voIds] also remains
-- the currency of the dict-slot cardinality (`leadInferredPred`), which has nothing to
-- say about a ground argument.  When [voArgs] is non-empty, [voIds] holds the ids of exactly
-- its BARE-TYVAR positions, in order.
public export data VecObl = VecObl {
  voIface : IfaceRef,
  voIds : List Int,
  voArgs : List Mono,
}

-- The argument types of [o]: its vector, or the variables it is over in order.
export
vecOblTypes : VecObl -> List Mono
vecOblTypes o = match o.voArgs
  [] => map (id => TVar (Ref (Unbound id 0))) o.voIds
  args => args

-- ── small helpers ─────────────────────────────────────────────────────────
export
lookupAssocI : Int -> List (Int, b) -> Option b
lookupAssocI _ [] = None
lookupAssocI k ((k2, v) :: rest)
  | k == k2 = Some v
  | otherwise = lookupAssocI k rest

-- ── union-find core ───────────────────────────────────────────────────────
-- PERF (issue #115): this is a union-find FIND, and it PATH-COMPRESSES.  Without
-- compression it was the compiler's worst performance defect: `unifyVars` links the
-- current root to the *fresh* var it meets (`bindVar c1 (TVar c2)`), so inferring a
-- single large declaration — an N-arm `match` whose arms all unify against one
-- result var, an N-element list literal — builds a Link chain of length N.  Every
-- later `normalize`/`rootIdOf` of any var in that class then walked O(N) links, and
-- the post-inference walkers (`dispatchMonoAt`, `setNumlitFloatsGo`, `monoUnboundIds`)
-- plus the Chunk-D numlit scans do that once per literal ⇒ O(N²) link steps, on a
-- non-allocating hot loop that no allocation-graded gate could see.  Compression
-- makes it amortized near-O(1) and leaves the ROOT IDENTITY untouched — this is a
-- representation change only, so no program's inferred type moves.
--
-- Returns the ARGUMENT ITSELF (never a rebuilt `TVar`) when already at a root, so
-- the overwhelmingly common case allocates nothing — the old multi-clause form's
-- `Unbound _ _ => TVar cell` rebuilt a cell on every call.  That is why this matches
-- on the whole parameter instead of destructuring it in the head: a multi-clause
-- definition cannot name the value it matched, so it cannot give it back unchanged.
export
normalize : Mono -> Mono
-- lint-disable-next-line rule-match-on-param
normalize m = match m
  TVar cell => match !cell
    Link t => normalizeLink cell t
    Unbound _ _ => m
  _ => m

-- Whether [ty] is the builtin `String`, under whatever qualifiers.
export
isTextType : Mono -> Bool
isTextType ty = match normalize ty
  TQual inner _ => isTextType inner
  TCon n o => sameTyConHead n o "String" OriginBuiltin
  _ => False

-- [cell] is a `Link` to [t]: resolve [t] to its root, re-point [cell] STRAIGHT at
-- that root, and return it.  The write happens only when the chain is longer than
-- one hop — a direct link is already compressed, so re-writing it would be pure cost.
-- Matches on the whole [t] for the same no-rebuild reason as `normalize` above.
export
normalizeLink : Ref Tyvar -> Mono -> Mono
-- lint-disable-next-line rule-match-on-param
normalizeLink cell t = match t
  TVar c2 => match !c2
    Unbound _ _ => t
    Link t2 =>
      let r = normalizeLink c2 t2
      cell := Link r
      r
  _ => t

-- [onRows] and [onAuthorities] of the rows and authorities that stand at one place in two
-- types of one shape, a value's qualifier among them where both types have one.
export
eachIndexPair : (EffRow -> EffRow -> Unit) ->
  (Authority -> Authority -> Unit) ->
  Mono ->
  Mono ->
  Unit
eachIndexPair onRows onAuthorities a b = go a b
  where
    go s t = match (normalize s, normalize t)
      (TQual x p, TQual y q) =>
        onAuthorities p q
        go x y
      (TQual x _, y) => go x y
      (x, TQual y _) => go x y
      (TApp f x, TApp g y) =>
        go f g
        go x y
      (TFun x r y, TFun z q w) =>
        go x z
        onRows r q
        go y w
      (TEff r, TEff q) => onRows r q
      (TAuth p, TAuth q) => onAuthorities p q
      _ => ()

-- ── rendering ─────────────────────────────────────────────────────────────
export
ppScheme : Scheme -> String
ppScheme (Forall _ _ _ residual force t) =
  let ctx = Ref (namesWithBounds residual)
  let cnt = Ref 0
  let body = ppBinding ctx cnt force t
  match openResiduals !ctx residual
    [] => body
    live => "\{contextText [] (renderResiduals ctx cnt live)} => \{body}"

-- The residuals a scheme's context still states, after its body was rendered
-- under [names].  A binder's bound that the body printed on the binder is not
-- one.  Nor is any other whose relation already holds (an upper bound the root
-- solved to the domain's top, a lower one it solved to the empty authority):
-- it constrains no use.  A binder's bound is not judged that way, since a
-- declaration's own variable holds within its bound by assumption.
openResiduals : TypeNames -> List AuthResidual -> List AuthResidual
openResiduals names residual =
  filterList
    (r => match binderBound r
      Some (cell, upper) => not (boundShown names cell upper)
      None => not (authHolds r.arLower r.arUpper))
    residual

-- Whether a named argument printed the bound [upper] of [cell]: the bound it
-- wrote, or that bound as a path reads it, which a use of a text bound is held
-- to as well.
boundShown : TypeNames -> Ref Authvar -> Authority -> Bool
boundShown names cell upper =
  IdMap.has (authvarId cell) names.tnBoundShown
    && any
      (written => sameBound written upper || pathReadingOf written upper)
      (IdMap.get (authvarId cell) names.tnBounds)

sameBound : Authority -> Authority -> Bool
sameBound a b = boundOrder a == boundOrder b && authSubN a b && authSubN b a

boundOrder : Authority -> String
boundOrder a = orderKey (authDomainTop a)

-- Whether [other] is the text bound [text] as a path reads it.
pathReadingOf : Authority -> Authority -> Bool
pathReadingOf text other =
  boundOrder text == ""
    && boundOrder other == "path"
    && sameBound (authNorm (authRetag (PPath None) text)) other

-- A residual that bounds one binder by a term with no variable, the relation a
-- signature writes on the binder: `(p : String @FileRead "cfg/*")`.
export
binderBound : AuthResidual -> Option (Ref Authvar, Authority)
binderBound r = match (authNorm r.arLower, authNorm r.arUpper)
  (AVar cell, upper) if not
    (r.arExact || authIsTop upper || authHasVars upper) => Some (cell, upper)
  _ => None

-- A naming context that knows the bound a named argument writes for each
-- binder [residual] bounds, so the body's named argument prints it
-- (`ppDomain`).
namesWithBounds : List AuthResidual -> TypeNames
namesWithBounds residual =
  let bounds = filterMap binderBound residual
  let boundsOn cell =
    map snd (filterList (b => authvarId (fst b) == authvarId cell) bounds)
  { noTypeNames |
    tnBounds =
      IdMap.fromList
        (filterMap
          ((cell, _) =>
            map
              (written => (authvarId cell, written))
              (writtenBound (boundsOn cell)))
          bounds),
  }

-- The one bound a named argument writes for a binder bounded by [bounds]: the
-- only one, or of a text bound and its path reading the text.  A binder
-- bounded any other way keeps its bounds in the context.
writtenBound : List Authority -> Option Authority
writtenBound [only] = Some only
writtenBound [a, b]
  | pathReadingOf a b = Some a
  | pathReadingOf b a = Some b
writtenBound _ = None

-- A scheme's context: one class constraint alone reads bare (`Num a =>`); a
-- residual, or several entries, are parenthesised (`(p <= d) =>`,
-- `(Num n, p <= d) =>`).
contextText : List String -> List String -> String
contextText [c] [] = c
contextText classes residuals =
  "(" ++ joinWith ", " (classes ++ residuals) ++ ")"

-- Each residual as `lower <= upper`, under the naming context the body was
-- rendered in, so a binder reads the same on both sides of `=>`.
export
renderResiduals : Ref TypeNames -> Ref Int -> List AuthResidual -> List String
renderResiduals ctx cnt residual =
  sortUniqS
    (map
      (r => "\{ppAuthArg ctx cnt r.arLower} <= \{ppAuthArg ctx cnt r.arUpper}")
      residual)

ppBinding : Ref TypeNames -> Ref Int -> EffRow -> Mono -> String
ppBinding ctx cnt force t = match rowFlat force
  ([], []) => ppGo ctx cnt 0 t
  flat => ppEffectPrefix ctx cnt flat ++ ppGo ctx cnt 2 t

ppEffectPrefix : Ref TypeNames ->
  Ref Int ->
  (List Atom, List (Ref Effvar)) ->
  String
ppEffectPrefix _ _ ([], []) = ""
ppEffectPrefix ctx cnt (labels, members) =
  let atoms = renderAtomsWith (ppAuthvarName ctx cnt) labels
  let tails = joinWith " | " (map (ppEffvarName ctx) members)
  let inside =
    if atoms == "" then
      tails
    else if tails == "" then
      atoms
    else
      "\{atoms} | \{tails}"
  "<\{inside}> "

-- Render a scheme WITH its constraint context (`Num a => a -> a -> a`).  The
-- constraint tyvar ids are threaded through the SAME ctx/cnt that renders the
-- body, so a constraint's letter matches the body's (id → letter shared).  The
-- body is rendered FIRST so ctx already carries the body's letter assignments
-- when the constraints reuse it via nameOf.  Constraints are rendered+sorted+
-- deduped for a stable display order.  Empty list ⇒ plain ppScheme (no `=>`).
-- Single-vs-multiple form mirrors ppConstrDoc in tools/doc.mdk (`Num a =>` /
-- `(Num a, Ord b) =>`).
export
ppSchemeCon : List VecObl -> Scheme -> String
ppSchemeCon [] s = ppScheme s
ppSchemeCon cons (Forall _ _ _ residual force t) =
  let ctx = Ref (namesWithBounds residual)
  let cnt = Ref 0
  let body = ppBinding ctx cnt force t
  let classes = sortUniqS (renderConstraintCtx ctx cnt cons)
  "\{contextText classes (renderResiduals ctx cnt (openResiduals !ctx residual))} => \{body}"

-- a predicate renders with its WHOLE argument vector — `Ix a i =>`, not the
-- `(Ix a, Ix i) =>` two-1-ary-facts rendering the shattered representation produced
-- before #607.
-- An interface prints as its spelling, qualified by its declaring module only when
-- the context holds another interface of that spelling.
export
renderConstraintCtx : Ref TypeNames -> Ref Int -> List VecObl -> List String
renderConstraintCtx ctx cnt xs0 = go xs0
  where
    labelOf = ifaceLabelAmong (map (o => o.voIface) xs0)
    go [] = []
    go (o :: rest) =
      -- #1161: a vector-carrying entry renders its WHOLE argument vector under the SAME
      -- naming context as the body, so `Ix a Bool =>` prints with its ground argument
      -- instead of degrading to `Ix a`.  An ids-only entry renders exactly as before.
      -- #1952: ARGUMENT precedence (3), not 2.  At prec 2 `wrapIf (prec > 2)` leaves an
      -- application BARE, so a STRUCTURED predicate argument printed as `Conv Wrap a b =>` —
      -- which is not the same predicate: it reads as a four-argument context and does not
      -- round-trip through the parser.  This is SOURCE SYNTAX (`check --types`, LSP hover,
      -- inlay hints all show it as a signature), so it owes the parens unconditionally, at
      -- arity 1 as much as at arity 2.  Bare-tyvar and nullary-`TCon` arguments are atoms and
      -- render identically at either precedence, so `Num a =>` / `Ix a Bool =>` do not move —
      -- and the compiler's and stdlib's own declared contexts are all bare-tyvar 1-ary, so
      -- neither the snapshot corpus nor the self-compile fixpoint sees this at all.
      let s =
        if isEmptyL o.voArgs then
          joinWith
            " "
            (labelOf o.voIface :: map (id => nameOf ctx cnt id) o.voIds)
        else
          joinWith " " (labelOf o.voIface :: map (ppGo ctx cnt 3) o.voArgs)
      s :: go rest

-- The goal [iface args] as a program writes it, its variables named in their own order.
export
ppGoal : IfaceRef -> List Mono -> String
ppGoal iface args =
  joinWith " " (iface.irName :: ppEach (Ref noTypeNames) (Ref 0) 3 args)

-- [ir]'s name, qualified by its declaring module when [others] holds a different
-- interface of the same spelling.
export
ifaceLabelAmong : List IfaceRef -> IfaceRef -> String
ifaceLabelAmong others ir =
  if anyList (sharesSpelling ir) others then
    qualifiedIfaceLabel ir
  else
    ir.irName

sharesSpelling : IfaceRef -> IfaceRef -> Bool
sharesSpelling a b =
  a.irName == b.irName
    && not (sameTyConHead a.irName a.irOrigin b.irName b.irOrigin)

-- An interface's name qualified by its declaring module (`mb.Sz`).  An interface
-- with no module origin renders bare, and so does one declared by the flat
-- single-file entry: `"__user__"` is a synthetic id, not a name the user wrote.
export
qualifiedIfaceLabel : IfaceRef -> String
qualifiedIfaceLabel ir = qualifiedLabel ir.irOrigin ir.irName

-- [name], declared at [origin], qualified as `qualifiedIfaceLabel` says.
export
qualifiedLabel : TyConOrigin -> String -> String
qualifiedLabel (OriginModule "__user__") name = name
qualifiedLabel (OriginModule m) name = "\{m}.\{name}"
qualifiedLabel _ name = name

export
ppMono : Mono -> String
ppMono t =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  ppGo ctx cnt 0 t

export
letters : String
letters = "abcdefghijklmnopqrstuvwxyz"

-- The names one rendering has given its variables: by variable, the names in use, and
-- the number the next effect variable's name is tried at, below which every one is taken.
-- [tnBounds] is the bound a scheme states for a binder, by the binder's variable, and
-- [tnBoundShown] those of them a named argument has printed.
export data TypeNames = TypeNames {
  tnById : Map Int String,
  tnTaken : Map String Unit,
  tnEffect : Int,
  tnBounds : Map Int Authority,
  tnBoundShown : Map Int Unit,
}

export
noTypeNames : TypeNames
noTypeNames = TypeNames {
  tnById = IdMap.empty,
  tnTaken = IdMap.empty,
  tnEffect = 1,
  tnBounds = IdMap.empty,
  tnBoundShown = IdMap.empty,
}

-- The names [given] states, the first for a variable listed twice.
export
typeNamesOf : List (Int, String) -> TypeNames
typeNamesOf given =
  foldRight ((id, name) names => withTypeName id name names) noTypeNames given

withTypeName : Int -> String -> TypeNames -> TypeNames
withTypeName id name names = { names |
  tnById = IdMap.insert id name names.tnById,
  tnTaken = IdMap.insert name () names.tnTaken,
}

export
typeNameOf : Int -> TypeNames -> Option String
typeNameOf id names = IdMap.get id names.tnById

nameTaken : String -> TypeNames -> Bool
nameTaken name names = IdMap.has name names.tnTaken

nameOf : Ref TypeNames -> Ref Int -> Int -> String
nameOf ctx cnt id = match typeNameOf id !ctx
  Some s => s
  None => assignName ctx cnt id

-- The next letter no variable in this context already answers to: an
-- authority takes its binder's own name (`ppAuthvarName`), so a letter handed
-- out later must skip it, or `<Net a | a>` would name two variables one way.
-- `e` is an effect variable's (`effectNameOf`), whichever of the two is met first.
export
assignName : Ref TypeNames -> Ref Int -> Int -> String
assignName ctx cnt id = go ()
  where
    go () =
      let n = !cnt
      cnt := n + 1
      let s =
        if n < 26 then stringSlice n (n + 1) letters else "t" ++ intToString n
      if s == "e" || nameTaken s !ctx then
        go ()
      else
        ctx := withTypeName id s !ctx
        s

-- An effect variable's name: `e`, `e2`, `e3`, …, the first that nothing in this
-- context answers to.
effectNameOf : Ref TypeNames -> Int -> String
effectNameOf ctx id =
  let key = effvarNameKey id
  match typeNameOf key !ctx
    Some s => s
    None =>
      let (n, s) = firstEffectName (!ctx).tnEffect !ctx
      ctx := { withTypeName key s !ctx | tnEffect = n + 1 }
      s

firstEffectName : Int -> TypeNames -> (Int, String)
firstEffectName n used =
  let s = if n == 1 then "e" else "e\{intToString n}"
  if nameTaken s used then firstEffectName (n + 1) used else (n, s)

-- The name of the constant that stands in for signature variable [id] while an
-- instance is matched with that variable rigid.  No type or type variable can
-- spell it, and it prints as the variable it stands for.
export
standInName : Int -> String
standInName id = "%sig\{intToString id}"

standInId : String -> Option Int
standInId n = andThen (stripPrefix "%sig" n) stringToInt

export
ppGo : Ref TypeNames -> Ref Int -> Int -> Mono -> String
ppGo ctx cnt prec t = match normalize t
  TVar cell => ppVar ctx cnt cell
  TCon n _ => ppConName n
  -- Same renderer as `TCon`: a rigid prints as its own type-parameter name
  -- (`ppConName` is the tuple-tag de-mangler and is the identity on any name
  -- that is not a `__tupleN__` tag).  Byte-identical to the pre-split output.
  TRigid n => match standInId n
    Some id => nameOf ctx cnt id
    None => ppConName n
  TApp a b => ppApp ctx cnt prec a b
  TFun a eff b => ppFun ctx cnt prec a eff b
  TEff r => ppEffArg ctx cnt r
  TQual inner q => ppQual ctx cnt prec inner q
  TAuth q => ppAuthArg ctx cnt q

-- An index argument: the top is `*`, the spelling a signature writes; any
-- other term renders as it does after `@`.
export
ppAuthArg : Ref TypeNames -> Ref Int -> Authority -> String
ppAuthArg ctx cnt q = match authNorm q
  q2 if authIsTop q2 => "*"
  AConst (PProduct (_ :: _)) => "(" ++ ppAuthority ctx cnt q ++ ")"
  AProduct _ => "(" ++ ppAuthority ctx cnt q ++ ")"
  _ => ppAuthority ctx cnt q

-- `T @p` outside an arrow domain (an arrow domain renders as the named
-- argument `(p : T)` in `ppFun`, the form a signature writes).
export
ppQual : Ref TypeNames -> Ref Int -> Int -> Mono -> Authority -> String
ppQual ctx cnt prec inner q
  | authIsTop q = ppGo ctx cnt prec inner
  | otherwise =
    wrapIf (prec > 2) "\{ppGo ctx cnt 3 inner} @\{ppQualTerm ctx cnt q}"

-- A qualifier's term as `@` reads it: a name or a string bare, a path or a
-- program name under its label, a set or a product's axes in parentheses.
ppQualTerm : Ref TypeNames -> Ref Int -> Authority -> String
ppQualTerm ctx cnt q = match authNorm q
  AConst (PSet _) => "(" ++ ppAuthority ctx cnt q ++ ")"
  AConst (PProduct _) => "(" ++ ppAuthority ctx cnt q ++ ")"
  AProduct _ => "(" ++ ppAuthority ctx cnt q ++ ")"
  _ => renderQualifierWith (ppAuthvarName ctx cnt) q

-- The authority term without a leading space, under the shared naming context.
export
ppAuthority : Ref TypeNames -> Ref Int -> Authority -> String
ppAuthority ctx cnt q =
  let s = renderAuthorityWith (ppAuthvarName ctx cnt) q
  if stringLength s > 0 && stringSlice 0 1 s == " " then
    stringSlice 1 (stringLength s) s
  else
    s

-- A signature binder's own name where it has one and is not already taken by
-- a different variable in this context; otherwise a letter from a private
-- namespace, as an effect variable takes one.
export
ppAuthvarName : Ref TypeNames -> Ref Int -> Ref Authvar -> String
ppAuthvarName ctx cnt cell =
  let key = authvarId cell + 2000000
  match typeNameOf key !ctx
    Some s => s
    None => match authvarName cell
      Some n =>
        if nameTaken n !ctx then
          assignName ctx cnt key
        else
          ctx := withTypeName key n !ctx
          n
      None => assignName ctx cnt key

-- Render a row sitting in type-argument position (the `e` of `Async e a`).  Bare
-- open tail → the row var's name (reads `Async e a`); labels → `<IO>`/`<IO | e>`;
-- closed empty → `<>`.
export
ppEffArg : Ref TypeNames -> Ref Int -> EffRow -> String
ppEffArg ctx cnt r = match effrowNorm r
  EffRow labels tail =>
    let lbl = match labels
      [] => ""
      ls => renderAtomsWith (ppAuthvarName ctx cnt) ls
    let tailS = match tail
      Some cell => ppEffvarName ctx cell
      None => ""
    -- #821: a bare join in an index slot renders parenthesised, `(e | e2)`,
    -- which is also its written form; with labels, `<L | e | e2>`.
    match tail
      Some cell =>
        if isJoinCell cell && lbl == "" then
          "(" ++ tailS ++ ")"
        else
          ppEffArgFmt lbl tailS
      None => ppEffArgFmt lbl tailS

-- The key a naming context files the row variable [id] under, apart from the type
-- variables', whose ids it shares.
export
effvarNameKey : Int -> Int
effvarNameKey id = id + 1000000

export
ppEffvarName : Ref TypeNames -> Ref Effvar -> String
ppEffvarName ctx cell =
  joinWith
    " | "
    (map
      (m => effectNameOf ctx (effvarId m))
      (snd (rowFlat (EffRow [] (Some cell)))))

export
ppEffArgFmt : String -> String -> String
ppEffArgFmt l t
  | l == "" && t == "" = "<>"
  | l == "" = t
  | t == "" = "<" ++ l ++ ">"
  | otherwise = "<\{l} | \{t}>"

export
ppVar : Ref TypeNames -> Ref Int -> Ref Tyvar -> String
ppVar ctx cnt cell = match !cell
  Unbound id _ => nameOf ctx cnt id
  Link _ => "_"

export
ppApp : Ref TypeNames -> Ref Int -> Int -> Mono -> Mono -> String
ppApp ctx cnt prec a b = match tupleSpine (TApp a b)
  -- a fully-saturated `__tupleN__` spine renders back to surface `(e1, …, eN)`
  Some ts => "(" ++ joinWith ", " (ppEach ctx cnt 0 ts) ++ ")"
  None =>
    let sa = ppGo ctx cnt 2 a
    let sb = ppGo ctx cnt 3 b
    wrapIf (prec > 2) "\{sa} \{sb}"

export
ppFun : Ref TypeNames -> Ref Int -> Int -> Mono -> EffRow -> Mono -> String
ppFun ctx cnt prec a eff b =
  let sa = ppDomain ctx cnt a
  let se = ppEffectPrefix ctx cnt (rowFlat eff)
  let sb = ppGo ctx cnt 1 b
  wrapIf (prec > 1) "\{sa} -> \{se}\{sb}"

-- A qualified arrow domain renders as the named argument that introduces
-- it, `(p : T)`, with the bound the scheme states for the binder,
-- `(p : T @FileRead "cfg/*")`, and the domain the binder writes, `(p : T @L*)`,
-- so a printed scheme is the signature a user would write.
ppDomain : Ref TypeNames -> Ref Int -> Mono -> String
ppDomain ctx cnt a = match normalize a
  -- the qualifier read through its links: a cell solved to another variable
  -- is that variable, never a fresh binder
  TQual inner q => match authNorm q
    AVar cell =>
      if isSome (typeNameOf (authvarId cell + 2000000) !ctx) then
        ppGo ctx cnt 2 a
      else
        let domain = optionOr "" (map (b => b.abDomain) (authvarBinder cell))
        let bound = ppBinderBound ctx cnt cell
        "(\{ppAuthvarName ctx cnt cell} : \{ppGo ctx cnt 0 inner}\{bound}\{domain})"
    _ => ppGo ctx cnt 2 a
  _ => ppGo ctx cnt 2 a

-- The bound the scheme states for the binder [cell], as its named argument
-- writes it after the type, noted as printed there.
ppBinderBound : Ref TypeNames -> Ref Int -> Ref Authvar -> String
ppBinderBound ctx cnt cell =
  let names = !ctx
  match IdMap.get (authvarId cell) names.tnBounds
    -- a type takes one `@`, so a binder that writes its domain keeps its bound
    -- in the context
    Some bound if all (b => b.abDomain == "") (authvarBinder cell) =>
      ctx := { names |
        tnBoundShown = IdMap.insert (authvarId cell) () names.tnBoundShown,
      }
      " @\{ppQualTerm ctx cnt bound}"
    _ => ""

export
effStr : List Atom -> String
effStr [] = ""
effStr labels = "<" ++ renderAtoms labels ++ "> "

export
ppEach : Ref TypeNames -> Ref Int -> Int -> List Mono -> List String
ppEach ctx cnt prec xs0 = go xs0
  where
    go [] = []
    go (t :: ts) =
      let s = ppGo ctx cnt prec t
      s :: go ts

export
wrapIf : Bool -> String -> String
wrapIf True s = "(" ++ s ++ ")"
wrapIf False s = s

-- render a PREDICATE's argument vector against one shared naming ctx, at ARGUMENT
-- precedence — so `List a` in an argument slot prints as `(List a)`.
-- NOT `ppMonosShared`, and not a candidate for merging with it: that one renders
-- the dispatch monos at prec 2, where `wrapIf (prec > 2)` leaves an application
-- BARE.  For a predicate whose arguments are themselves applications that is
-- ambiguous — `Index List a Int a` reads as either a 3-argument or a 5-argument
-- predicate — and the whole value of naming the goal is that the reader can match it
-- against the impl heads printed beside it.  `cohPpEach` (prec 0) has the same
-- problem.  Same shared-naming-context discipline as both, one precedence up.
export
ppPredArgsShared : List Mono -> String
ppPredArgsShared ms = joinWith " " (ppEach (Ref noTypeNames) (Ref 0) 3 ms)

-- Native Gap C: the arity-distinguished tuple dispatch tag (`__tuple2__`, …),
-- byte-identical to `dispatch_keys.tupleHeadTag`.  Stamped as the RKey route tag at a
-- tuple method site so each arity routes to its own impl group / lifted define.
export
tupleHeadTagTc : Int -> String
tupleHeadTagTc n = "__tuple" ++ intToString n ++ "__"

-- collect a left-spine `TApp` into (head, args-in-application-order),
-- normalizing at each level so a linked head resolves.
export
spineParts : Mono -> (Mono, List Mono)
spineParts t = go t []
  where
    go t args = match normalize t
      TApp a b => go a (b :: args)
      other => (other, args)

-- recognise a fully-saturated tuple spine (arity >= 2 — `()`/Unit stays
-- `TCon "Unit"`, never a tuple); return its element monos in order.
export
tupleSpine : Mono -> Option (List Mono)
tupleSpine t = match spineParts t
  (TCon n _, args) =>
    if listLen args >= 2 && n == tupleHeadTagTc (listLen args) then
      Some args
    else
      None
  -- #1110 answer-preserving, and deliberately not "simplified" away.  A rigid
  -- variable can be the head of an application spine (`fromAstTypeVarApp` builds
  -- `TApp (TRigid h) …` at a row-slot arg), and before the split such a head was
  -- a `TCon` and reached the arm above.  A type parameter spelled `__tupleN__`
  -- is absurd but lexically legal, so dropping this arm would be a real — if
  -- unreachable-in-corpus — answer change.  Keep the answer; fix it with the
  -- rest of I6.1.
  (TRigid n, args) =>
    if listLen args >= 2 && n == tupleHeadTagTc (listLen args) then
      Some args
    else
      None
  _ => None

-- arity a `__tupleN__` tag string names (else None) — bounded probe so a bare
-- or PARTIAL tuple ctor never leaks the raw `__tupleN__` tag into a message.
-- The prefix test comes first because the probe builds one tag string for each
-- arity it tries, and nearly every name asked about is no tuple tag.
export
tupleTagArity : String -> Option Int
tupleTagArity n = if startsWith "__tuple" n then tupleTagArityGo n 2 else None

export
tupleTagArityGo : String -> Int -> Option Int
tupleTagArityGo n k
  | k > 32 = None
  | tupleHeadTagTc k == n = Some k
  | otherwise = tupleTagArityGo n (k + 1)

export
commaStr : Int -> String
commaStr n = if n <= 0 then "" else "," ++ commaStr (n - 1)

-- render a bare/partial tuple constructor as the surface-less `(,)`/`(,,)` head
-- (only reached when a tuple spine is UNSATURATED, e.g. an arity-mismatch
-- message); a saturated spine renders `(e1, …)` via ppApp before reaching here.
export
ppConName : String -> String
ppConName n = match tupleTagArity n
  Some k => "(" ++ commaStr (k - 1) ++ ")"
  None => n

-- render the dispatch monos space-separated under ONE shared naming context
-- so distinct free vars don't all collapse
-- to "a".  Concrete heads (the only case that reaches an error) render as the
-- type name.
export
ppMonosShared : List Mono -> String
ppMonosShared ms =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  joinWith " " (ppEachShared ctx cnt ms)

export
ppEachShared : Ref TypeNames -> Ref Int -> List Mono -> List String
ppEachShared ctx cnt ms = map (ppGo ctx cnt 2) ms

-- pretty-print an AST type
export
ppTy : Ty -> String
ppTy (TyCon { tyConName = n }) = ppConName n
ppTy (TyVar n) = n
ppTy (TyApp a b) = "\{ppTy a} \{ppTyAtom b}"
ppTy (TyFun a b) = "\{ppTyFunArg a} -> \{ppTy b}"
ppTy (TyTuple ts) = "(" ++ joinWith ", " (map ppTy ts) ++ ")"
ppTy (TyEffect effs tail t) = "<\{ppEffInsideTy effs tail}> \{ppTy t}"
-- A label-free join takes the parenthesised type-argument spelling it is
-- written in (`f (e | e2) b`), matching tools/printer.mdk.
ppTy (TyRow [] (a :: b :: rest) _) = "(\{joinWith " | " (a :: b :: rest)})"
-- A bare row atom (#997): same row rendering as `TyEffect` above, minus the
-- wrapped type it has none of.
ppTy (TyRow effs tail _) = "<\{ppEffInsideTy effs tail}>"
ppTy (TyAuth ps _) = authTermsSurface escStr ps
ppTy (TyConstrained cs t) = "\{ppConstraints cs} => \{ppTy t}"
ppTy (TyNamed n t d) = "(\{n} : \{ppTy t}\{binderDomainSurface d})"
ppTy (TyQual t ns _) = "\{ppTyAtom t} \{qualifierSource escStr ns}"

-- shared `<...>` row-body renderer for `TyEffect`/`TyRow` (factored out of
-- `TyEffect`'s arm above so `TyRow` doesn't duplicate it — lint's
-- rule-duplicate-body would flag an inlined copy).
export
ppEffInsideTy : List EffAtomTy -> List String -> String
ppEffInsideTy effs tails =
  let labs = map ppEffAtomTy effs
  match tails
    [] => joinWith ", " labs
    _ =>
      let tls = joinWith " | " tails
      match effs
        [] => tls
        _ => "\{joinWith ", " labs} | \{tls}"

-- effect atom renderer for ppTy: the label and its written parameter.
export
ppEffAtomTy : EffAtomTy -> String
ppEffAtomTy a = effAtomSurface escStr a

-- single constraint: no outer parens; multiple: wrap in parens (mirrors OCaml)
export
ppConstraints : List Constraint -> String
ppConstraints [c] = ppConstraint c
ppConstraints cs = "(" ++ joinWith ", " (map ppConstraint cs) ++ ")"

-- argument of `->`: wrap TyFun (prec>=1) but not TyApp (prec<2)
export
ppTyFunArg : Ty -> String
ppTyFunArg (TyFun a b) = "(" ++ ppTy (TyFun a b) ++ ")"
ppTyFunArg t = ppTy t

-- argument of application: wrap TyFun (prec>=1), TyApp (prec>=2) and a
-- qualified type, whose qualifier would otherwise read as the application's
export
ppTyAtom : Ty -> String
ppTyAtom (TyFun a b) = "(" ++ ppTy (TyFun a b) ++ ")"
ppTyAtom (TyApp a b) = "(" ++ ppTy (TyApp a b) ++ ")"
ppTyAtom (t@(TyQual _ _ _)) = "(\{ppTy t})"
ppTyAtom t = ppTy t

export
ppConstraint : Constraint -> String
ppConstraint (Constraint { constraintHead = iface, constraintArgs = [] }) =
  iface
ppConstraint (Constraint { constraintHead = iface, constraintArgs = tys }) =
  "\{iface} \{joinWith " " (map ppTyAtom tys)}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "AuthBinder" true) (mem "Authority" true) (mem "Authvar" true) (mem "authvarBinder" false) (mem "authvarId" false) (mem "authvarName" false) (mem "authDomainTop" false) (mem "authHasVars" false) (mem "authNorm" false) (mem "authIsTop" false) (mem "authHolds" false) (mem "authRetag" false) (mem "authSubN" false) (mem "renderAuthorityWith" false) (mem "renderQualifierWith" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "renderAtoms" false) (mem "renderAtomsWith" false) (mem "Atom" true) (mem "effrowNorm" false) (mem "rowFlat" false) (mem "effvarId" false) (mem "isJoinCell" false) (mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "Constraint" true) (mem "TyConOrigin" true) (mem "EffAtomTy" true) (mem "effAtomSurface" false) (mem "binderDomainSurface" false) (mem "qualifierSource" false) (mem "authTermsSurface" false) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false) (mem "stripPrefix" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "listLen" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "joinWith" false) (mem "sortUniqS" false) (mem "escStr" false))))
(DData Public "Mono" () ((variant "TVar" (ConPos (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (variant "TCon" (ConPos (TyCon "String") (TyCon "TyConOrigin"))) (variant "TRigid" (ConPos (TyCon "String"))) (variant "TApp" (ConPos (TyCon "Mono") (TyCon "Mono"))) (variant "TFun" (ConPos (TyCon "Mono") (TyCon "EffRow") (TyCon "Mono"))) (variant "TEff" (ConPos (TyCon "EffRow"))) (variant "TQual" (ConPos (TyCon "Mono") (TyCon "Authority"))) (variant "TAuth" (ConPos (TyCon "Authority")))) ())
(DData Public "Tyvar" () ((variant "Unbound" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "Link" (ConPos (TyCon "Mono")))) ())
(DData Public "Scheme" () ((variant "Forall" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyCon "EffRow") (TyCon "Mono")))) ())
(DData Public "AuthResidual" () ((variant "AuthResidual" (ConNamed (field "arLower" (TyCon "Authority")) (field "arUpper" (TyCon "Authority")) (field "arExact" (TyCon "Bool"))))) ())
(DData Public "IfaceRef" () ((variant "IfaceRef" (ConNamed (field "irName" (TyCon "String")) (field "irOrigin" (TyCon "TyConOrigin"))))) ())
(DData Public "VecObl" () ((variant "VecObl" (ConNamed (field "voIface" (TyCon "IfaceRef")) (field "voIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "voArgs" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DTypeSig true "vecOblTypes" (TyFun (TyCon "VecObl") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "vecOblTypes" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "voArgs") (arm (PList) () (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EVar "id")) (ELit (LInt 0))))))) (EFieldAccess (EVar "o") "voIds"))) (arm (PVar "args") () (EVar "args"))))
(DTypeSig true "lookupAssocI" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyVar "b"))) (TyApp (TyCon "Option") (TyVar "b")))))
(DFunDef false "lookupAssocI" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupAssocI" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "k2")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupAssocI") (EVar "k")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "normalize" (TyFun (TyCon "Mono") (TyCon "Mono")))
(DFunDef false "normalize" ((PVar "m")) (EMatch (EVar "m") (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Link" (PVar "t")) () (EApp (EApp (EVar "normalizeLink") (EVar "cell")) (EVar "t"))) (arm (PCon "Unbound" PWild PWild) () (EVar "m")))) (arm PWild () (EVar "m"))))
(DTypeSig true "isTextType" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTextType" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "isTextType") (EVar "inner"))) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "n")) (EVar "o")) (ELit (LString "String"))) (EVar "OriginBuiltin"))) (arm PWild () (EVar "False"))))
(DTypeSig true "normalizeLink" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "normalizeLink" ((PVar "cell") (PVar "t")) (EMatch (EVar "t") (arm (PCon "TVar" (PVar "c2")) () (EMatch (EUnOp "!" (EVar "c2")) (arm (PCon "Unbound" PWild PWild) () (EVar "t")) (arm (PCon "Link" (PVar "t2")) () (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "normalizeLink") (EVar "c2")) (EVar "t2"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Link") (EVar "r")))) (DoExpr (EVar "r")))))) (arm PWild () (EVar "t"))))
(DTypeSig true "eachIndexPair" (TyFun (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))) (TyFun (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "eachIndexPair" ((PVar "onRows") (PVar "onAuthorities") (PVar "a") (PVar "b")) (ELetGroup ((lgb "go" (clause ((PVar "s") (PVar "t")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "s")) (EApp (EVar "normalize") (EVar "t"))) (arm (PTuple (PCon "TQual" (PVar "x") (PVar "p")) (PCon "TQual" (PVar "y") (PVar "q"))) () (EBlock (DoExpr (EApp (EApp (EVar "onAuthorities") (EVar "p")) (EVar "q"))) (DoExpr (EApp (EApp (EVar "go") (EVar "x")) (EVar "y"))))) (arm (PTuple (PCon "TQual" (PVar "x") PWild) (PVar "y")) () (EApp (EApp (EVar "go") (EVar "x")) (EVar "y"))) (arm (PTuple (PVar "x") (PCon "TQual" (PVar "y") PWild)) () (EApp (EApp (EVar "go") (EVar "x")) (EVar "y"))) (arm (PTuple (PCon "TApp" (PVar "f") (PVar "x")) (PCon "TApp" (PVar "g") (PVar "y"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "f")) (EVar "g"))) (DoExpr (EApp (EApp (EVar "go") (EVar "x")) (EVar "y"))))) (arm (PTuple (PCon "TFun" (PVar "x") (PVar "r") (PVar "y")) (PCon "TFun" (PVar "z") (PVar "q") (PVar "w"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "x")) (EVar "z"))) (DoExpr (EApp (EApp (EVar "onRows") (EVar "r")) (EVar "q"))) (DoExpr (EApp (EApp (EVar "go") (EVar "y")) (EVar "w"))))) (arm (PTuple (PCon "TEff" (PVar "r")) (PCon "TEff" (PVar "q"))) () (EApp (EApp (EVar "onRows") (EVar "r")) (EVar "q"))) (arm (PTuple (PCon "TAuth" (PVar "p")) (PCon "TAuth" (PVar "q"))) () (EApp (EApp (EVar "onAuthorities") (EVar "p")) (EVar "q"))) (arm PWild () (ELit LUnit)))))) (EApp (EApp (EVar "go") (EVar "a")) (EVar "b"))))
(DTypeSig true "ppScheme" (TyFun (TyCon "Scheme") (TyCon "String")))
(DFunDef false "ppScheme" ((PCon "Forall" PWild PWild PWild (PVar "residual") (PVar "force") (PVar "t"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EApp (EVar "namesWithBounds") (EVar "residual")))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "ppBinding") (EVar "ctx")) (EVar "cnt")) (EVar "force")) (EVar "t"))) (DoExpr (EMatch (EApp (EApp (EVar "openResiduals") (EUnOp "!" (EVar "ctx"))) (EVar "residual")) (arm (PList) () (EVar "body")) (arm (PVar "live") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "contextText") (EListLit)) (EApp (EApp (EApp (EVar "renderResiduals") (EVar "ctx")) (EVar "cnt")) (EVar "live"))))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))))
(DTypeSig false "openResiduals" (TyFun (TyCon "TypeNames") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyApp (TyCon "List") (TyCon "AuthResidual")))))
(DFunDef false "openResiduals" ((PVar "names") (PVar "residual")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EMatch (EApp (EVar "binderBound") (EVar "r")) (arm (PCon "Some" (PTuple (PVar "cell") (PVar "upper"))) () (EApp (EVar "not") (EApp (EApp (EApp (EVar "boundShown") (EVar "names")) (EVar "cell")) (EVar "upper")))) (arm (PCon "None") () (EApp (EVar "not") (EApp (EApp (EVar "authHolds") (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper"))))))) (EVar "residual")))
(DTypeSig false "boundShown" (TyFun (TyCon "TypeNames") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "boundShown" ((PVar "names") (PVar "cell") (PVar "upper")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "names") "tnBoundShown")) (EApp (EApp (EVar "any") (ELam ((PVar "written")) (EBinOp "||" (EApp (EApp (EVar "sameBound") (EVar "written")) (EVar "upper")) (EApp (EApp (EVar "pathReadingOf") (EVar "written")) (EVar "upper"))))) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "names") "tnBounds")))))
(DTypeSig false "sameBound" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "sameBound" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "boundOrder") (EVar "a")) (EApp (EVar "boundOrder") (EVar "b"))) (EApp (EApp (EVar "authSubN") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "authSubN") (EVar "b")) (EVar "a"))))
(DTypeSig false "boundOrder" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "boundOrder" ((PVar "a")) (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "a"))))
(DTypeSig false "pathReadingOf" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "pathReadingOf" ((PVar "text") (PVar "other")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "boundOrder") (EVar "text")) (ELit (LString ""))) (EBinOp "==" (EApp (EVar "boundOrder") (EVar "other")) (ELit (LString "path")))) (EApp (EApp (EVar "sameBound") (EApp (EVar "authNorm") (EApp (EApp (EVar "authRetag") (EApp (EVar "PPath") (EVar "None"))) (EVar "text")))) (EVar "other"))))
(DTypeSig true "binderBound" (TyFun (TyCon "AuthResidual") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Authority")))))
(DFunDef false "binderBound" ((PVar "r")) (EMatch (ETuple (EApp (EVar "authNorm") (EFieldAccess (EVar "r") "arLower")) (EApp (EVar "authNorm") (EFieldAccess (EVar "r") "arUpper"))) (arm (PTuple (PCon "AVar" (PVar "cell")) (PVar "upper")) ((GBool (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "r") "arExact") (EApp (EVar "authIsTop") (EVar "upper"))) (EApp (EVar "authHasVars") (EVar "upper")))))) (EApp (EVar "Some") (ETuple (EVar "cell") (EVar "upper")))) (arm PWild () (EVar "None"))))
(DTypeSig false "namesWithBounds" (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyCon "TypeNames")))
(DFunDef false "namesWithBounds" ((PVar "residual")) (EBlock (DoLet false false (PVar "bounds") (EApp (EApp (EVar "filterMap") (EVar "binderBound")) (EVar "residual"))) (DoLet false true (PVar "boundsOn") (ELam ((PVar "cell")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "authvarId") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "authvarId") (EVar "cell"))))) (EVar "bounds"))))) (DoExpr (ERecordUpdate (EVar "noTypeNames") ((fa "tnBounds" (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "cell") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "written")) (ETuple (EApp (EVar "authvarId") (EVar "cell")) (EVar "written")))) (EApp (EVar "writtenBound") (EApp (EVar "boundsOn") (EVar "cell")))))) (EVar "bounds")))))))))
(DTypeSig false "writtenBound" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "writtenBound" ((PList (PVar "only"))) (EApp (EVar "Some") (EVar "only")))
(DFunDef false "writtenBound" ((PList (PVar "a") (PVar "b"))) (EIf (EApp (EApp (EVar "pathReadingOf") (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "a")) (EIf (EApp (EApp (EVar "pathReadingOf") (EVar "b")) (EVar "a")) (EApp (EVar "Some") (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "writtenBound" (PWild) (EVar "None"))
(DTypeSig false "contextText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "contextText" ((PList (PVar "c")) (PList)) (EVar "c"))
(DFunDef false "contextText" ((PVar "classes") (PVar "residuals")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EBinOp "++" (EVar "classes") (EVar "residuals")))) (ELit (LString ")"))))
(DTypeSig true "renderResiduals" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "renderResiduals" ((PVar "ctx") (PVar "cnt") (PVar "residual")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppAuthArg") (EVar "ctx")) (EVar "cnt")) (EFieldAccess (EVar "r") "arLower")))) (ELit (LString " <= "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppAuthArg") (EVar "ctx")) (EVar "cnt")) (EFieldAccess (EVar "r") "arUpper")))) (ELit (LString ""))))) (EVar "residual"))))
(DTypeSig false "ppBinding" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "String"))))))
(DFunDef false "ppBinding" ((PVar "ctx") (PVar "cnt") (PVar "force") (PVar "t")) (EMatch (EApp (EVar "rowFlat") (EVar "force")) (arm (PTuple (PList) (PList)) () (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "t"))) (arm (PVar "flat") () (EBinOp "++" (EApp (EApp (EApp (EVar "ppEffectPrefix") (EVar "ctx")) (EVar "cnt")) (EVar "flat")) (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "t"))))))
(DTypeSig false "ppEffectPrefix" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "String")))))
(DFunDef false "ppEffectPrefix" (PWild PWild (PTuple (PList) (PList))) (ELit (LString "")))
(DFunDef false "ppEffectPrefix" ((PVar "ctx") (PVar "cnt") (PTuple (PVar "labels") (PVar "members"))) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "renderAtomsWith") (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt"))) (EVar "labels"))) (DoLet false false (PVar "tails") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (EApp (EVar "ppEffvarName") (EVar "ctx"))) (EVar "members")))) (DoLet false false (PVar "inside") (EIf (EBinOp "==" (EVar "atoms") (ELit (LString ""))) (EVar "tails") (EIf (EBinOp "==" (EVar "tails") (ELit (LString ""))) (EVar "atoms") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "atoms"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "tails"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "inside"))) (ELit (LString "> "))))))
(DTypeSig true "ppSchemeCon" (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "Scheme") (TyCon "String"))))
(DFunDef false "ppSchemeCon" ((PList) (PVar "s")) (EApp (EVar "ppScheme") (EVar "s")))
(DFunDef false "ppSchemeCon" ((PVar "cons") (PCon "Forall" PWild PWild PWild (PVar "residual") (PVar "force") (PVar "t"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EApp (EVar "namesWithBounds") (EVar "residual")))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "ppBinding") (EVar "ctx")) (EVar "cnt")) (EVar "force")) (EVar "t"))) (DoLet false false (PVar "classes") (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "renderConstraintCtx") (EVar "ctx")) (EVar "cnt")) (EVar "cons")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "contextText") (EVar "classes")) (EApp (EApp (EApp (EVar "renderResiduals") (EVar "ctx")) (EVar "cnt")) (EApp (EApp (EVar "openResiduals") (EUnOp "!" (EVar "ctx"))) (EVar "residual")))))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))
(DTypeSig true "renderConstraintCtx" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "renderConstraintCtx" ((PVar "ctx") (PVar "cnt") (PVar "xs0")) (ELetGroup ((lgb "labelOf" (clause () (EApp (EVar "ifaceLabelAmong") (EApp (EApp (EVar "map") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voIface"))) (EVar "xs0"))))) (lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "s") (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "o") "voArgs")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "labelOf") (EFieldAccess (EVar "o") "voIface")) (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EApp (EApp (EApp (EVar "nameOf") (EVar "ctx")) (EVar "cnt")) (EVar "id")))) (EFieldAccess (EVar "o") "voIds")))) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "labelOf") (EFieldAccess (EVar "o") "voIface")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3)))) (EFieldAccess (EVar "o") "voArgs")))))) (DoExpr (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "ppGoal" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "ppGoal" ((PVar "iface") (PVar "args")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EFieldAccess (EVar "iface") "irName") (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args")))))
(DTypeSig true "ifaceLabelAmong" (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyCon "IfaceRef") (TyCon "String"))))
(DFunDef false "ifaceLabelAmong" ((PVar "others") (PVar "ir")) (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "sharesSpelling") (EVar "ir"))) (EVar "others")) (EApp (EVar "qualifiedIfaceLabel") (EVar "ir")) (EFieldAccess (EVar "ir") "irName")))
(DTypeSig false "sharesSpelling" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "sharesSpelling" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "irName") (EFieldAccess (EVar "b") "irName")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "a") "irName")) (EFieldAccess (EVar "a") "irOrigin")) (EFieldAccess (EVar "b") "irName")) (EFieldAccess (EVar "b") "irOrigin")))))
(DTypeSig true "qualifiedIfaceLabel" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "qualifiedIfaceLabel" ((PVar "ir")) (EApp (EApp (EVar "qualifiedLabel") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))
(DTypeSig true "qualifiedLabel" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifiedLabel" ((PCon "OriginModule" (PLit (LString "__user__"))) (PVar "name")) (EVar "name"))
(DFunDef false "qualifiedLabel" ((PCon "OriginModule" (PVar "m")) (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "qualifiedLabel" (PWild (PVar "name")) (EVar "name"))
(DTypeSig true "ppMono" (TyFun (TyCon "Mono") (TyCon "String")))
(DFunDef false "ppMono" ((PVar "t")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "t")))))
(DTypeSig true "letters" (TyCon "String"))
(DFunDef false "letters" () (ELit (LString "abcdefghijklmnopqrstuvwxyz")))
(DData Abstract "TypeNames" () ((variant "TypeNames" (ConNamed (field "tnById" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "String"))) (field "tnTaken" (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Unit"))) (field "tnEffect" (TyCon "Int")) (field "tnBounds" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Authority"))) (field "tnBoundShown" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DTypeSig true "noTypeNames" (TyCon "TypeNames"))
(DFunDef false "noTypeNames" () (ERecordCreate "TypeNames" ((fa "tnById" (EVar "IdMap.empty")) (fa "tnTaken" (EVar "IdMap.empty")) (fa "tnEffect" (ELit (LInt 1))) (fa "tnBounds" (EVar "IdMap.empty")) (fa "tnBoundShown" (EVar "IdMap.empty")))))
(DTypeSig true "typeNamesOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "TypeNames")))
(DFunDef false "typeNamesOf" ((PVar "given")) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PTuple (PVar "id") (PVar "name")) (PVar "names")) (EApp (EApp (EApp (EVar "withTypeName") (EVar "id")) (EVar "name")) (EVar "names")))) (EVar "noTypeNames")) (EVar "given")))
(DTypeSig false "withTypeName" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "TypeNames") (TyCon "TypeNames")))))
(DFunDef false "withTypeName" ((PVar "id") (PVar "name") (PVar "names")) (ERecordUpdate (EVar "names") ((fa "tnById" (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EVar "name")) (EFieldAccess (EVar "names") "tnById"))) (fa "tnTaken" (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "names") "tnTaken"))))))
(DTypeSig true "typeNameOf" (TyFun (TyCon "Int") (TyFun (TyCon "TypeNames") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "typeNameOf" ((PVar "id") (PVar "names")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EFieldAccess (EVar "names") "tnById")))
(DTypeSig false "nameTaken" (TyFun (TyCon "String") (TyFun (TyCon "TypeNames") (TyCon "Bool"))))
(DFunDef false "nameTaken" ((PVar "name") (PVar "names")) (EApp (EApp (EVar "IdMap.has") (EVar "name")) (EFieldAccess (EVar "names") "tnTaken")))
(DTypeSig false "nameOf" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "nameOf" ((PVar "ctx") (PVar "cnt") (PVar "id")) (EMatch (EApp (EApp (EVar "typeNameOf") (EVar "id")) (EUnOp "!" (EVar "ctx"))) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "assignName") (EVar "ctx")) (EVar "cnt")) (EVar "id")))))
(DTypeSig true "assignName" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "assignName" ((PVar "ctx") (PVar "cnt") (PVar "id")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "cnt"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cnt")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PVar "s") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 26))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "letters")) (EBinOp "++" (ELit (LString "t")) (EApp (EVar "intToString") (EVar "n"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString "e"))) (EApp (EApp (EVar "nameTaken") (EVar "s")) (EUnOp "!" (EVar "ctx")))) (EApp (EVar "go") (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctx")) (EApp (EApp (EApp (EVar "withTypeName") (EVar "id")) (EVar "s")) (EUnOp "!" (EVar "ctx"))))) (DoExpr (EVar "s"))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "effectNameOf" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "effectNameOf" ((PVar "ctx") (PVar "id")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "effvarNameKey") (EVar "id"))) (DoExpr (EMatch (EApp (EApp (EVar "typeNameOf") (EVar "key")) (EUnOp "!" (EVar "ctx"))) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "n") (PVar "s")) (EApp (EApp (EVar "firstEffectName") (EFieldAccess (EUnOp "!" (EVar "ctx")) "tnEffect")) (EUnOp "!" (EVar "ctx")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctx")) (ERecordUpdate (EApp (EApp (EApp (EVar "withTypeName") (EVar "key")) (EVar "s")) (EUnOp "!" (EVar "ctx"))) ((fa "tnEffect" (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoExpr (EVar "s"))))))))
(DTypeSig false "firstEffectName" (TyFun (TyCon "Int") (TyFun (TyCon "TypeNames") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "firstEffectName" ((PVar "n") (PVar "used")) (EBlock (DoLet false false (PVar "s") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "e")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (DoExpr (EIf (EApp (EApp (EVar "nameTaken") (EVar "s")) (EVar "used")) (EApp (EApp (EVar "firstEffectName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "used")) (ETuple (EVar "n") (EVar "s"))))))
(DTypeSig true "standInName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "standInName" ((PVar "id")) (EBinOp "++" (EBinOp "++" (ELit (LString "%sig")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString ""))))
(DTypeSig false "standInId" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "standInId" ((PVar "n")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "%sig"))) (EVar "n"))) (EVar "stringToInt")))
(DTypeSig true "ppGo" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "String"))))))
(DFunDef false "ppGo" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "ppVar") (EVar "ctx")) (EVar "cnt")) (EVar "cell"))) (arm (PCon "TCon" (PVar "n") PWild) () (EApp (EVar "ppConName") (EVar "n"))) (arm (PCon "TRigid" (PVar "n")) () (EMatch (EApp (EVar "standInId") (EVar "n")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EApp (EVar "nameOf") (EVar "ctx")) (EVar "cnt")) (EVar "id"))) (arm (PCon "None") () (EApp (EVar "ppConName") (EVar "n"))))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EApp (EApp (EApp (EVar "ppApp") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "a")) (EVar "b"))) (arm (PCon "TFun" (PVar "a") (PVar "eff") (PVar "b")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ppFun") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "a")) (EVar "eff")) (EVar "b"))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EApp (EVar "ppEffArg") (EVar "ctx")) (EVar "cnt")) (EVar "r"))) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EApp (EApp (EApp (EApp (EApp (EVar "ppQual") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "inner")) (EVar "q"))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "ppAuthArg") (EVar "ctx")) (EVar "cnt")) (EVar "q")))))
(DTypeSig true "ppAuthArg" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "ppAuthArg" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PVar "q2") ((GBool (EApp (EVar "authIsTop") (EVar "q2")))) (ELit (LString "*"))) (arm (PCon "AConst" (PCon "PProduct" (PCons PWild PWild))) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm (PCon "AProduct" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm PWild () (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q")))))
(DTypeSig true "ppQual" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyCon "String")))))))
(DFunDef false "ppQual" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "inner") (PVar "q")) (EIf (EApp (EVar "authIsTop") (EVar "q")) (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "inner")) (EIf (EVar "otherwise") (EApp (EApp (EVar "wrapIf") (EBinOp ">" (EVar "prec") (ELit (LInt 2)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "inner")))) (ELit (LString " @"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppQualTerm") (EVar "ctx")) (EVar "cnt")) (EVar "q")))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ppQualTerm" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "ppQualTerm" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AConst" (PCon "PSet" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm (PCon "AConst" (PCon "PProduct" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm (PCon "AProduct" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm PWild () (EApp (EApp (EVar "renderQualifierWith") (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt"))) (EVar "q")))))
(DTypeSig true "ppAuthority" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "ppAuthority" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "renderAuthorityWith") (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt"))) (EVar "q"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString " ")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "s")))))
(DTypeSig true "ppAuthvarName" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")))))
(DFunDef false "ppAuthvarName" ((PVar "ctx") (PVar "cnt") (PVar "cell")) (EBlock (DoLet false false (PVar "key") (EBinOp "+" (EApp (EVar "authvarId") (EVar "cell")) (ELit (LInt 2000000)))) (DoExpr (EMatch (EApp (EApp (EVar "typeNameOf") (EVar "key")) (EUnOp "!" (EVar "ctx"))) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EMatch (EApp (EVar "authvarName") (EVar "cell")) (arm (PCon "Some" (PVar "n")) () (EIf (EApp (EApp (EVar "nameTaken") (EVar "n")) (EUnOp "!" (EVar "ctx"))) (EApp (EApp (EApp (EVar "assignName") (EVar "ctx")) (EVar "cnt")) (EVar "key")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctx")) (EApp (EApp (EApp (EVar "withTypeName") (EVar "key")) (EVar "n")) (EUnOp "!" (EVar "ctx"))))) (DoExpr (EVar "n"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "assignName") (EVar "ctx")) (EVar "cnt")) (EVar "key")))))))))
(DTypeSig true "ppEffArg" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "EffRow") (TyCon "String")))))
(DFunDef false "ppEffArg" ((PVar "ctx") (PVar "cnt") (PVar "r")) (EMatch (EApp (EVar "effrowNorm") (EVar "r")) (arm (PCon "EffRow" (PVar "labels") (PVar "tail")) () (EBlock (DoLet false false (PVar "lbl") (EMatch (EVar "labels") (arm (PList) () (ELit (LString ""))) (arm (PVar "ls") () (EApp (EApp (EVar "renderAtomsWith") (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt"))) (EVar "ls"))))) (DoLet false false (PVar "tailS") (EMatch (EVar "tail") (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "ppEffvarName") (EVar "ctx")) (EVar "cell"))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EMatch (EVar "tail") (arm (PCon "Some" (PVar "cell")) () (EIf (EBinOp "&&" (EApp (EVar "isJoinCell") (EVar "cell")) (EBinOp "==" (EVar "lbl") (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "tailS")) (ELit (LString ")"))) (EApp (EApp (EVar "ppEffArgFmt") (EVar "lbl")) (EVar "tailS")))) (arm (PCon "None") () (EApp (EApp (EVar "ppEffArgFmt") (EVar "lbl")) (EVar "tailS")))))))))
(DTypeSig true "effvarNameKey" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "effvarNameKey" ((PVar "id")) (EBinOp "+" (EVar "id") (ELit (LInt 1000000))))
(DTypeSig true "ppEffvarName" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String"))))
(DFunDef false "ppEffvarName" ((PVar "ctx") (PVar "cell")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "effectNameOf") (EVar "ctx")) (EApp (EVar "effvarId") (EVar "m"))))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))))
(DTypeSig true "ppEffArgFmt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ppEffArgFmt" ((PVar "l") (PVar "t")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "l") (ELit (LString ""))) (EBinOp "==" (EVar "t") (ELit (LString "")))) (ELit (LString "<>")) (EIf (EBinOp "==" (EVar "l") (ELit (LString ""))) (EVar "t") (EIf (EBinOp "==" (EVar "t") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EVar "l")) (ELit (LString ">"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ">"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "ppVar" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "String")))))
(DFunDef false "ppVar" ((PVar "ctx") (PVar "cnt") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") PWild) () (EApp (EApp (EApp (EVar "nameOf") (EVar "ctx")) (EVar "cnt")) (EVar "id"))) (arm (PCon "Link" PWild) () (ELit (LString "_")))))
(DTypeSig true "ppApp" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String")))))))
(DFunDef false "ppApp" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "a") (PVar "b")) (EMatch (EApp (EVar "tupleSpine") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))) (arm (PCon "Some" (PVar "ts")) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "ts")))) (ELit (LString ")")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sa") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "a"))) (DoLet false false (PVar "sb") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "b"))) (DoExpr (EApp (EApp (EVar "wrapIf") (EBinOp ">" (EVar "prec") (ELit (LInt 2)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString "")))))))))
(DTypeSig true "ppFun" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "String"))))))))
(DFunDef false "ppFun" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "a") (PVar "eff") (PVar "b")) (EBlock (DoLet false false (PVar "sa") (EApp (EApp (EApp (EVar "ppDomain") (EVar "ctx")) (EVar "cnt")) (EVar "a"))) (DoLet false false (PVar "se") (EApp (EApp (EApp (EVar "ppEffectPrefix") (EVar "ctx")) (EVar "cnt")) (EApp (EVar "rowFlat") (EVar "eff")))) (DoLet false false (PVar "sb") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 1))) (EVar "b"))) (DoExpr (EApp (EApp (EVar "wrapIf") (EBinOp ">" (EVar "prec") (ELit (LInt 1)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "se"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString "")))))))
(DTypeSig false "ppDomain" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "ppDomain" ((PVar "ctx") (PVar "cnt") (PVar "a")) (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AVar" (PVar "cell")) () (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "typeNameOf") (EBinOp "+" (EApp (EVar "authvarId") (EVar "cell")) (ELit (LInt 2000000)))) (EUnOp "!" (EVar "ctx")))) (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "a")) (EBlock (DoLet false false (PVar "domain") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "abDomain"))) (EApp (EVar "authvarBinder") (EVar "cell"))))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EVar "ppBinderBound") (EVar "ctx")) (EVar "cnt")) (EVar "cell"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt")) (EVar "cell")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "inner")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "bound"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "domain"))) (ELit (LString ")"))))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "a"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "a")))))
(DTypeSig false "ppBinderBound" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")))))
(DFunDef false "ppBinderBound" ((PVar "ctx") (PVar "cnt") (PVar "cell")) (EBlock (DoLet false false (PVar "names") (EUnOp "!" (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "names") "tnBounds")) (arm (PCon "Some" (PVar "bound")) ((GBool (EApp (EApp (EVar "all") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "abDomain") (ELit (LString ""))))) (EApp (EVar "authvarBinder") (EVar "cell"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctx")) (ERecordUpdate (EVar "names") ((fa "tnBoundShown" (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EFieldAccess (EVar "names") "tnBoundShown"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString " @")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppQualTerm") (EVar "ctx")) (EVar "cnt")) (EVar "bound")))) (ELit (LString "")))))) (arm PWild () (ELit (LString "")))))))
(DTypeSig true "effStr" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "effStr" ((PList)) (ELit (LString "")))
(DFunDef false "effStr" ((PVar "labels")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "renderAtoms") (EVar "labels"))) (ELit (LString "> "))))
(DTypeSig true "ppEach" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ppEach" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "t"))) (DoExpr (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "ts")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "wrapIf" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "wrapIf" ((PCon "True") (PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))))
(DFunDef false "wrapIf" ((PCon "False") (PVar "s")) (EVar "s"))
(DTypeSig true "ppPredArgsShared" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))
(DFunDef false "ppPredArgsShared" ((PVar "ms")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "ms"))))
(DTypeSig true "tupleHeadTagTc" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "tupleHeadTagTc" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "__tuple")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "__"))))
(DTypeSig true "spineParts" (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "spineParts" ((PVar "t")) (ELetGroup ((lgb "go" (clause ((PVar "t") (PVar "args")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "go") (EVar "a")) (EBinOp "::" (EVar "b") (EVar "args")))) (arm (PVar "other") () (ETuple (EVar "other") (EVar "args"))))))) (EApp (EApp (EVar "go") (EVar "t")) (EListLit))))
(DTypeSig true "tupleSpine" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "tupleSpine" ((PVar "t")) (EMatch (EApp (EVar "spineParts") (EVar "t")) (arm (PTuple (PCon "TCon" (PVar "n") PWild) (PVar "args")) () (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "args")) (ELit (LInt 2))) (EBinOp "==" (EVar "n") (EApp (EVar "tupleHeadTagTc") (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "Some") (EVar "args")) (EVar "None"))) (arm (PTuple (PCon "TRigid" (PVar "n")) (PVar "args")) () (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "args")) (ELit (LInt 2))) (EBinOp "==" (EVar "n") (EApp (EVar "tupleHeadTagTc") (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "Some") (EVar "args")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig true "tupleTagArity" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "tupleTagArity" ((PVar "n")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "__tuple"))) (EVar "n")) (EApp (EApp (EVar "tupleTagArityGo") (EVar "n")) (ELit (LInt 2))) (EVar "None")))
(DTypeSig true "tupleTagArityGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tupleTagArityGo" ((PVar "n") (PVar "k")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 32))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "tupleHeadTagTc") (EVar "k")) (EVar "n")) (EApp (EVar "Some") (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EVar "tupleTagArityGo") (EVar "n")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "commaStr" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "commaStr" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (ELit (LString ",")) (EApp (EVar "commaStr") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTypeSig true "ppConName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ppConName" ((PVar "n")) (EMatch (EApp (EVar "tupleTagArity") (EVar "n")) (arm (PCon "Some" (PVar "k")) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "commaStr") (EBinOp "-" (EVar "k") (ELit (LInt 1))))) (ELit (LString ")")))) (arm (PCon "None") () (EVar "n"))))
(DTypeSig true "ppMonosShared" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))
(DFunDef false "ppMonosShared" ((PVar "ms")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EVar "ppEachShared") (EVar "ctx")) (EVar "cnt")) (EVar "ms"))))))
(DTypeSig true "ppEachShared" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ppEachShared" ((PVar "ctx") (PVar "cnt") (PVar "ms")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2)))) (EVar "ms")))
(DTypeSig true "ppTy" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTy" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "ppConName") (EVar "n")))
(DFunDef false "ppTy" ((PCon "TyVar" (PVar "n"))) (EVar "n"))
(DFunDef false "ppTy" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyAtom") (EVar "b")))) (ELit (LString ""))))
(DFunDef false "ppTy" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppTyFunArg") (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "b")))) (ELit (LString ""))))
(DFunDef false "ppTy" ((PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppTy")) (EVar "ts")))) (ELit (LString ")"))))
(DFunDef false "ppTy" ((PCon "TyEffect" (PVar "effs") (PVar "tail") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "effs")) (EVar "tail")))) (ELit (LString "> "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ""))))
(DFunDef false "ppTy" ((PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (ELit (LString ")"))))
(DFunDef false "ppTy" ((PCon "TyRow" (PVar "effs") (PVar "tail") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "effs")) (EVar "tail")))) (ELit (LString ">"))))
(DFunDef false "ppTy" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "ps")))
(DFunDef false "ppTy" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppConstraints") (EVar "cs")))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ""))))
(DFunDef false "ppTy" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "ppTy" ((PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppTyAtom") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ns")))) (ELit (LString ""))))
(DTypeSig true "ppEffInsideTy" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ppEffInsideTy" ((PVar "effs") (PVar "tails")) (EBlock (DoLet false false (PVar "labs") (EApp (EApp (EVar "map") (EVar "ppEffAtomTy")) (EVar "effs"))) (DoExpr (EMatch (EVar "tails") (arm (PList) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labs"))) (arm PWild () (EBlock (DoLet false false (PVar "tls") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))) (DoExpr (EMatch (EVar "effs") (arm (PList) () (EVar "tls")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labs")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "tls"))) (ELit (LString ""))))))))))))
(DTypeSig true "ppEffAtomTy" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "ppEffAtomTy" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStr")) (EVar "a")))
(DTypeSig true "ppConstraints" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "String")))
(DFunDef false "ppConstraints" ((PList (PVar "c"))) (EApp (EVar "ppConstraint") (EVar "c")))
(DFunDef false "ppConstraints" ((PVar "cs")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "ppConstraint")) (EVar "cs")))) (ELit (LString ")"))))
(DTypeSig true "ppTyFunArg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTyFunArg" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "ppTyFunArg" ((PVar "t")) (EApp (EVar "ppTy") (EVar "t")))
(DTypeSig true "ppTyAtom" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTyAtom" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "ppTyAtom" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "ppTyAtom" ((PAs "t" (PCon "TyQual" PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ")"))))
(DFunDef false "ppTyAtom" ((PVar "t")) (EApp (EVar "ppTy") (EVar "t")))
(DTypeSig true "ppConstraint" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "ppConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PList))) false)) (EVar "iface"))
(DFunDef false "ppConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "tys"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "tys"))))) (ELit (LString ""))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "AuthBinder" true) (mem "Authority" true) (mem "Authvar" true) (mem "authvarBinder" false) (mem "authvarId" false) (mem "authvarName" false) (mem "authDomainTop" false) (mem "authHasVars" false) (mem "authNorm" false) (mem "authIsTop" false) (mem "authHolds" false) (mem "authRetag" false) (mem "authSubN" false) (mem "renderAuthorityWith" false) (mem "renderQualifierWith" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "renderAtoms" false) (mem "renderAtomsWith" false) (mem "Atom" true) (mem "effrowNorm" false) (mem "rowFlat" false) (mem "effvarId" false) (mem "isJoinCell" false) (mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "Constraint" true) (mem "TyConOrigin" true) (mem "EffAtomTy" true) (mem "effAtomSurface" false) (mem "binderDomainSurface" false) (mem "qualifierSource" false) (mem "authTermsSurface" false) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false) (mem "stripPrefix" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "listLen" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "joinWith" false) (mem "sortUniqS" false) (mem "escStr" false))))
(DData Public "Mono" () ((variant "TVar" (ConPos (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (variant "TCon" (ConPos (TyCon "String") (TyCon "TyConOrigin"))) (variant "TRigid" (ConPos (TyCon "String"))) (variant "TApp" (ConPos (TyCon "Mono") (TyCon "Mono"))) (variant "TFun" (ConPos (TyCon "Mono") (TyCon "EffRow") (TyCon "Mono"))) (variant "TEff" (ConPos (TyCon "EffRow"))) (variant "TQual" (ConPos (TyCon "Mono") (TyCon "Authority"))) (variant "TAuth" (ConPos (TyCon "Authority")))) ())
(DData Public "Tyvar" () ((variant "Unbound" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "Link" (ConPos (TyCon "Mono")))) ())
(DData Public "Scheme" () ((variant "Forall" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyCon "EffRow") (TyCon "Mono")))) ())
(DData Public "AuthResidual" () ((variant "AuthResidual" (ConNamed (field "arLower" (TyCon "Authority")) (field "arUpper" (TyCon "Authority")) (field "arExact" (TyCon "Bool"))))) ())
(DData Public "IfaceRef" () ((variant "IfaceRef" (ConNamed (field "irName" (TyCon "String")) (field "irOrigin" (TyCon "TyConOrigin"))))) ())
(DData Public "VecObl" () ((variant "VecObl" (ConNamed (field "voIface" (TyCon "IfaceRef")) (field "voIds" (TyApp (TyCon "List") (TyCon "Int"))) (field "voArgs" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DTypeSig true "vecOblTypes" (TyFun (TyCon "VecObl") (TyApp (TyCon "List") (TyCon "Mono"))))
(DFunDef false "vecOblTypes" ((PVar "o")) (EMatch (EFieldAccess (EVar "o") "voArgs") (arm (PList) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EVar "id")) (ELit (LInt 0))))))) (EFieldAccess (EVar "o") "voIds"))) (arm (PVar "args") () (EVar "args"))))
(DTypeSig true "lookupAssocI" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyVar "b"))) (TyApp (TyCon "Option") (TyVar "b")))))
(DFunDef false "lookupAssocI" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupAssocI" ((PVar "k") (PCons (PTuple (PVar "k2") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "k2")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupAssocI") (EVar "k")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "normalize" (TyFun (TyCon "Mono") (TyCon "Mono")))
(DFunDef false "normalize" ((PVar "m")) (EMatch (EVar "m") (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Link" (PVar "t")) () (EApp (EApp (EVar "normalizeLink") (EVar "cell")) (EVar "t"))) (arm (PCon "Unbound" PWild PWild) () (EVar "m")))) (arm PWild () (EVar "m"))))
(DTypeSig true "isTextType" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTextType" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "isTextType") (EVar "inner"))) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "n")) (EVar "o")) (ELit (LString "String"))) (EVar "OriginBuiltin"))) (arm PWild () (EVar "False"))))
(DTypeSig true "normalizeLink" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "normalizeLink" ((PVar "cell") (PVar "t")) (EMatch (EVar "t") (arm (PCon "TVar" (PVar "c2")) () (EMatch (EUnOp "!" (EVar "c2")) (arm (PCon "Unbound" PWild PWild) () (EVar "t")) (arm (PCon "Link" (PVar "t2")) () (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "normalizeLink") (EVar "c2")) (EVar "t2"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Link") (EVar "r")))) (DoExpr (EVar "r")))))) (arm PWild () (EVar "t"))))
(DTypeSig true "eachIndexPair" (TyFun (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))) (TyFun (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "eachIndexPair" ((PVar "onRows") (PVar "onAuthorities") (PVar "a") (PVar "b")) (ELetGroup ((lgb "go" (clause ((PVar "s") (PVar "t")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "s")) (EApp (EVar "normalize") (EVar "t"))) (arm (PTuple (PCon "TQual" (PVar "x") (PVar "p")) (PCon "TQual" (PVar "y") (PVar "q"))) () (EBlock (DoExpr (EApp (EApp (EVar "onAuthorities") (EVar "p")) (EVar "q"))) (DoExpr (EApp (EApp (EVar "go") (EVar "x")) (EVar "y"))))) (arm (PTuple (PCon "TQual" (PVar "x") PWild) (PVar "y")) () (EApp (EApp (EVar "go") (EVar "x")) (EVar "y"))) (arm (PTuple (PVar "x") (PCon "TQual" (PVar "y") PWild)) () (EApp (EApp (EVar "go") (EVar "x")) (EVar "y"))) (arm (PTuple (PCon "TApp" (PVar "f") (PVar "x")) (PCon "TApp" (PVar "g") (PVar "y"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "f")) (EVar "g"))) (DoExpr (EApp (EApp (EVar "go") (EVar "x")) (EVar "y"))))) (arm (PTuple (PCon "TFun" (PVar "x") (PVar "r") (PVar "y")) (PCon "TFun" (PVar "z") (PVar "q") (PVar "w"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "x")) (EVar "z"))) (DoExpr (EApp (EApp (EVar "onRows") (EVar "r")) (EVar "q"))) (DoExpr (EApp (EApp (EVar "go") (EVar "y")) (EVar "w"))))) (arm (PTuple (PCon "TEff" (PVar "r")) (PCon "TEff" (PVar "q"))) () (EApp (EApp (EVar "onRows") (EVar "r")) (EVar "q"))) (arm (PTuple (PCon "TAuth" (PVar "p")) (PCon "TAuth" (PVar "q"))) () (EApp (EApp (EVar "onAuthorities") (EVar "p")) (EVar "q"))) (arm PWild () (ELit LUnit)))))) (EApp (EApp (EVar "go") (EVar "a")) (EVar "b"))))
(DTypeSig true "ppScheme" (TyFun (TyCon "Scheme") (TyCon "String")))
(DFunDef false "ppScheme" ((PCon "Forall" PWild PWild PWild (PVar "residual") (PVar "force") (PVar "t"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EApp (EVar "namesWithBounds") (EVar "residual")))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "ppBinding") (EVar "ctx")) (EVar "cnt")) (EVar "force")) (EVar "t"))) (DoExpr (EMatch (EApp (EApp (EVar "openResiduals") (EUnOp "!" (EVar "ctx"))) (EVar "residual")) (arm (PList) () (EVar "body")) (arm (PVar "live") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "contextText") (EListLit)) (EApp (EApp (EApp (EVar "renderResiduals") (EVar "ctx")) (EVar "cnt")) (EVar "live"))))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))))
(DTypeSig false "openResiduals" (TyFun (TyCon "TypeNames") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyApp (TyCon "List") (TyCon "AuthResidual")))))
(DFunDef false "openResiduals" ((PVar "names") (PVar "residual")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EMatch (EApp (EVar "binderBound") (EVar "r")) (arm (PCon "Some" (PTuple (PVar "cell") (PVar "upper"))) () (EApp (EVar "not") (EApp (EApp (EApp (EVar "boundShown") (EVar "names")) (EVar "cell")) (EVar "upper")))) (arm (PCon "None") () (EApp (EVar "not") (EApp (EApp (EVar "authHolds") (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper"))))))) (EVar "residual")))
(DTypeSig false "boundShown" (TyFun (TyCon "TypeNames") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "boundShown" ((PVar "names") (PVar "cell") (PVar "upper")) (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "names") "tnBoundShown")) (EApp (EApp (EDictApp "any") (ELam ((PVar "written")) (EBinOp "||" (EApp (EApp (EVar "sameBound") (EVar "written")) (EVar "upper")) (EApp (EApp (EVar "pathReadingOf") (EVar "written")) (EVar "upper"))))) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "names") "tnBounds")))))
(DTypeSig false "sameBound" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "sameBound" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "boundOrder") (EVar "a")) (EApp (EVar "boundOrder") (EVar "b"))) (EApp (EApp (EVar "authSubN") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "authSubN") (EVar "b")) (EVar "a"))))
(DTypeSig false "boundOrder" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "boundOrder" ((PVar "a")) (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "a"))))
(DTypeSig false "pathReadingOf" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "pathReadingOf" ((PVar "text") (PVar "other")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "boundOrder") (EVar "text")) (ELit (LString ""))) (EBinOp "==" (EApp (EVar "boundOrder") (EVar "other")) (ELit (LString "path")))) (EApp (EApp (EVar "sameBound") (EApp (EVar "authNorm") (EApp (EApp (EVar "authRetag") (EApp (EVar "PPath") (EVar "None"))) (EVar "text")))) (EVar "other"))))
(DTypeSig true "binderBound" (TyFun (TyCon "AuthResidual") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Authority")))))
(DFunDef false "binderBound" ((PVar "r")) (EMatch (ETuple (EApp (EVar "authNorm") (EFieldAccess (EVar "r") "arLower")) (EApp (EVar "authNorm") (EFieldAccess (EVar "r") "arUpper"))) (arm (PTuple (PCon "AVar" (PVar "cell")) (PVar "upper")) ((GBool (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "r") "arExact") (EApp (EVar "authIsTop") (EVar "upper"))) (EApp (EVar "authHasVars") (EVar "upper")))))) (EApp (EVar "Some") (ETuple (EVar "cell") (EVar "upper")))) (arm PWild () (EVar "None"))))
(DTypeSig false "namesWithBounds" (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyCon "TypeNames")))
(DFunDef false "namesWithBounds" ((PVar "residual")) (EBlock (DoLet false false (PVar "bounds") (EApp (EApp (EMethodRef "filterMap") (EVar "binderBound")) (EVar "residual"))) (DoLet false true (PVar "boundsOn") (ELam ((PVar "cell")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "authvarId") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "authvarId") (EVar "cell"))))) (EVar "bounds"))))) (DoExpr (ERecordUpdate (EVar "noTypeNames") ((fa "tnBounds" (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "cell") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "written")) (ETuple (EApp (EVar "authvarId") (EVar "cell")) (EVar "written")))) (EApp (EVar "writtenBound") (EApp (EVar "boundsOn") (EVar "cell")))))) (EVar "bounds")))))))))
(DTypeSig false "writtenBound" (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "Authority"))))
(DFunDef false "writtenBound" ((PList (PVar "only"))) (EApp (EVar "Some") (EVar "only")))
(DFunDef false "writtenBound" ((PList (PVar "a") (PVar "b"))) (EIf (EApp (EApp (EVar "pathReadingOf") (EVar "a")) (EVar "b")) (EApp (EVar "Some") (EVar "a")) (EIf (EApp (EApp (EVar "pathReadingOf") (EVar "b")) (EVar "a")) (EApp (EVar "Some") (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "writtenBound" (PWild) (EVar "None"))
(DTypeSig false "contextText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "contextText" ((PList (PVar "c")) (PList)) (EVar "c"))
(DFunDef false "contextText" ((PVar "classes") (PVar "residuals")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EBinOp "++" (EVar "classes") (EVar "residuals")))) (ELit (LString ")"))))
(DTypeSig true "renderResiduals" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "renderResiduals" ((PVar "ctx") (PVar "cnt") (PVar "residual")) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppAuthArg") (EVar "ctx")) (EVar "cnt")) (EFieldAccess (EVar "r") "arLower")))) (ELit (LString " <= "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppAuthArg") (EVar "ctx")) (EVar "cnt")) (EFieldAccess (EVar "r") "arUpper")))) (ELit (LString ""))))) (EVar "residual"))))
(DTypeSig false "ppBinding" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "String"))))))
(DFunDef false "ppBinding" ((PVar "ctx") (PVar "cnt") (PVar "force") (PVar "t")) (EMatch (EApp (EVar "rowFlat") (EVar "force")) (arm (PTuple (PList) (PList)) () (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "t"))) (arm (PVar "flat") () (EBinOp "++" (EApp (EApp (EApp (EVar "ppEffectPrefix") (EVar "ctx")) (EVar "cnt")) (EDictApp "flat")) (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "t"))))))
(DTypeSig false "ppEffectPrefix" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "String")))))
(DFunDef false "ppEffectPrefix" (PWild PWild (PTuple (PList) (PList))) (ELit (LString "")))
(DFunDef false "ppEffectPrefix" ((PVar "ctx") (PVar "cnt") (PTuple (PVar "labels") (PVar "members"))) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "renderAtomsWith") (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt"))) (EVar "labels"))) (DoLet false false (PVar "tails") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppEffvarName") (EVar "ctx"))) (EVar "members")))) (DoLet false false (PVar "inside") (EIf (EBinOp "==" (EVar "atoms") (ELit (LString ""))) (EVar "tails") (EIf (EBinOp "==" (EVar "tails") (ELit (LString ""))) (EVar "atoms") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "atoms"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "tails"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "inside"))) (ELit (LString "> "))))))
(DTypeSig true "ppSchemeCon" (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "Scheme") (TyCon "String"))))
(DFunDef false "ppSchemeCon" ((PList) (PVar "s")) (EApp (EVar "ppScheme") (EVar "s")))
(DFunDef false "ppSchemeCon" ((PVar "cons") (PCon "Forall" PWild PWild PWild (PVar "residual") (PVar "force") (PVar "t"))) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EApp (EVar "namesWithBounds") (EVar "residual")))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "ppBinding") (EVar "ctx")) (EVar "cnt")) (EVar "force")) (EVar "t"))) (DoLet false false (PVar "classes") (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "renderConstraintCtx") (EVar "ctx")) (EVar "cnt")) (EVar "cons")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "contextText") (EVar "classes")) (EApp (EApp (EApp (EVar "renderResiduals") (EVar "ctx")) (EVar "cnt")) (EApp (EApp (EVar "openResiduals") (EUnOp "!" (EVar "ctx"))) (EVar "residual")))))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))))
(DTypeSig true "renderConstraintCtx" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "renderConstraintCtx" ((PVar "ctx") (PVar "cnt") (PVar "xs0")) (ELetGroup ((lgb "labelOf" (clause () (EApp (EVar "ifaceLabelAmong") (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voIface"))) (EVar "xs0"))))) (lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EBlock (DoLet false false (PVar "s") (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "o") "voArgs")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "labelOf") (EFieldAccess (EVar "o") "voIface")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EApp (EApp (EApp (EVar "nameOf") (EVar "ctx")) (EVar "cnt")) (EVar "id")))) (EFieldAccess (EVar "o") "voIds")))) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EApp (EVar "labelOf") (EFieldAccess (EVar "o") "voIface")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3)))) (EFieldAccess (EVar "o") "voArgs")))))) (DoExpr (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "ppGoal" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "ppGoal" ((PVar "iface") (PVar "args")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EFieldAccess (EVar "iface") "irName") (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "args")))))
(DTypeSig true "ifaceLabelAmong" (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyCon "IfaceRef") (TyCon "String"))))
(DFunDef false "ifaceLabelAmong" ((PVar "others") (PVar "ir")) (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "sharesSpelling") (EVar "ir"))) (EVar "others")) (EApp (EVar "qualifiedIfaceLabel") (EVar "ir")) (EFieldAccess (EVar "ir") "irName")))
(DTypeSig false "sharesSpelling" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "sharesSpelling" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "irName") (EFieldAccess (EVar "b") "irName")) (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "a") "irName")) (EFieldAccess (EVar "a") "irOrigin")) (EFieldAccess (EVar "b") "irName")) (EFieldAccess (EVar "b") "irOrigin")))))
(DTypeSig true "qualifiedIfaceLabel" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "qualifiedIfaceLabel" ((PVar "ir")) (EApp (EApp (EVar "qualifiedLabel") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))
(DTypeSig true "qualifiedLabel" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "qualifiedLabel" ((PCon "OriginModule" (PLit (LString "__user__"))) (PVar "name")) (EVar "name"))
(DFunDef false "qualifiedLabel" ((PCon "OriginModule" (PVar "m")) (PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DFunDef false "qualifiedLabel" (PWild (PVar "name")) (EVar "name"))
(DTypeSig true "ppMono" (TyFun (TyCon "Mono") (TyCon "String")))
(DFunDef false "ppMono" ((PVar "t")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "t")))))
(DTypeSig true "letters" (TyCon "String"))
(DFunDef false "letters" () (ELit (LString "abcdefghijklmnopqrstuvwxyz")))
(DData Abstract "TypeNames" () ((variant "TypeNames" (ConNamed (field "tnById" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "String"))) (field "tnTaken" (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Unit"))) (field "tnEffect" (TyCon "Int")) (field "tnBounds" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Authority"))) (field "tnBoundShown" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DTypeSig true "noTypeNames" (TyCon "TypeNames"))
(DFunDef false "noTypeNames" () (ERecordCreate "TypeNames" ((fa "tnById" (EVar "IdMap.empty")) (fa "tnTaken" (EVar "IdMap.empty")) (fa "tnEffect" (ELit (LInt 1))) (fa "tnBounds" (EVar "IdMap.empty")) (fa "tnBoundShown" (EVar "IdMap.empty")))))
(DTypeSig true "typeNamesOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "TypeNames")))
(DFunDef false "typeNamesOf" ((PVar "given")) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PTuple (PVar "id") (PVar "name")) (PVar "names")) (EApp (EApp (EApp (EVar "withTypeName") (EVar "id")) (EVar "name")) (EVar "names")))) (EVar "noTypeNames")) (EVar "given")))
(DTypeSig false "withTypeName" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "TypeNames") (TyCon "TypeNames")))))
(DFunDef false "withTypeName" ((PVar "id") (PVar "name") (PVar "names")) (ERecordUpdate (EVar "names") ((fa "tnById" (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EVar "name")) (EFieldAccess (EVar "names") "tnById"))) (fa "tnTaken" (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "names") "tnTaken"))))))
(DTypeSig true "typeNameOf" (TyFun (TyCon "Int") (TyFun (TyCon "TypeNames") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "typeNameOf" ((PVar "id") (PVar "names")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EFieldAccess (EVar "names") "tnById")))
(DTypeSig false "nameTaken" (TyFun (TyCon "String") (TyFun (TyCon "TypeNames") (TyCon "Bool"))))
(DFunDef false "nameTaken" ((PVar "name") (PVar "names")) (EApp (EApp (EVar "IdMap.has") (EVar "name")) (EFieldAccess (EVar "names") "tnTaken")))
(DTypeSig false "nameOf" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "nameOf" ((PVar "ctx") (PVar "cnt") (PVar "id")) (EMatch (EApp (EApp (EVar "typeNameOf") (EVar "id")) (EUnOp "!" (EVar "ctx"))) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "assignName") (EVar "ctx")) (EVar "cnt")) (EVar "id")))))
(DTypeSig true "assignName" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "assignName" ((PVar "ctx") (PVar "cnt") (PVar "id")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "cnt"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cnt")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PVar "s") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 26))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "letters")) (EBinOp "++" (ELit (LString "t")) (EApp (EVar "intToString") (EVar "n"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString "e"))) (EApp (EApp (EVar "nameTaken") (EVar "s")) (EUnOp "!" (EVar "ctx")))) (EApp (EVar "go") (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctx")) (EApp (EApp (EApp (EVar "withTypeName") (EVar "id")) (EVar "s")) (EUnOp "!" (EVar "ctx"))))) (DoExpr (EVar "s"))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "effectNameOf" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "effectNameOf" ((PVar "ctx") (PVar "id")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "effvarNameKey") (EVar "id"))) (DoExpr (EMatch (EApp (EApp (EVar "typeNameOf") (EVar "key")) (EUnOp "!" (EVar "ctx"))) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "n") (PVar "s")) (EApp (EApp (EVar "firstEffectName") (EFieldAccess (EUnOp "!" (EVar "ctx")) "tnEffect")) (EUnOp "!" (EVar "ctx")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctx")) (ERecordUpdate (EApp (EApp (EApp (EVar "withTypeName") (EVar "key")) (EVar "s")) (EUnOp "!" (EVar "ctx"))) ((fa "tnEffect" (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoExpr (EVar "s"))))))))
(DTypeSig false "firstEffectName" (TyFun (TyCon "Int") (TyFun (TyCon "TypeNames") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "firstEffectName" ((PVar "n") (PVar "used")) (EBlock (DoLet false false (PVar "s") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "e")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (DoExpr (EIf (EApp (EApp (EVar "nameTaken") (EVar "s")) (EVar "used")) (EApp (EApp (EVar "firstEffectName") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "used")) (ETuple (EVar "n") (EVar "s"))))))
(DTypeSig true "standInName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "standInName" ((PVar "id")) (EBinOp "++" (EBinOp "++" (ELit (LString "%sig")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString ""))))
(DTypeSig false "standInId" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "standInId" ((PVar "n")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "%sig"))) (EVar "n"))) (EVar "stringToInt")))
(DTypeSig true "ppGo" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "String"))))))
(DFunDef false "ppGo" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EVar "ppVar") (EVar "ctx")) (EVar "cnt")) (EVar "cell"))) (arm (PCon "TCon" (PVar "n") PWild) () (EApp (EVar "ppConName") (EVar "n"))) (arm (PCon "TRigid" (PVar "n")) () (EMatch (EApp (EVar "standInId") (EVar "n")) (arm (PCon "Some" (PVar "id")) () (EApp (EApp (EApp (EVar "nameOf") (EVar "ctx")) (EVar "cnt")) (EVar "id"))) (arm (PCon "None") () (EApp (EVar "ppConName") (EVar "n"))))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EApp (EApp (EApp (EVar "ppApp") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "a")) (EVar "b"))) (arm (PCon "TFun" (PVar "a") (PVar "eff") (PVar "b")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ppFun") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "a")) (EVar "eff")) (EVar "b"))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EApp (EVar "ppEffArg") (EVar "ctx")) (EVar "cnt")) (EVar "r"))) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EApp (EApp (EApp (EApp (EApp (EVar "ppQual") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "inner")) (EVar "q"))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "ppAuthArg") (EVar "ctx")) (EVar "cnt")) (EVar "q")))))
(DTypeSig true "ppAuthArg" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "ppAuthArg" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PVar "q2") ((GBool (EApp (EVar "authIsTop") (EVar "q2")))) (ELit (LString "*"))) (arm (PCon "AConst" (PCon "PProduct" (PCons PWild PWild))) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm (PCon "AProduct" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm PWild () (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q")))))
(DTypeSig true "ppQual" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Authority") (TyCon "String")))))))
(DFunDef false "ppQual" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "inner") (PVar "q")) (EIf (EApp (EVar "authIsTop") (EVar "q")) (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "inner")) (EIf (EVar "otherwise") (EApp (EApp (EVar "wrapIf") (EBinOp ">" (EVar "prec") (ELit (LInt 2)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "inner")))) (ELit (LString " @"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppQualTerm") (EVar "ctx")) (EVar "cnt")) (EVar "q")))) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ppQualTerm" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "ppQualTerm" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AConst" (PCon "PSet" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm (PCon "AConst" (PCon "PProduct" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm (PCon "AProduct" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EVar "q"))) (ELit (LString ")")))) (arm PWild () (EApp (EApp (EVar "renderQualifierWith") (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt"))) (EVar "q")))))
(DTypeSig true "ppAuthority" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Authority") (TyCon "String")))))
(DFunDef false "ppAuthority" ((PVar "ctx") (PVar "cnt") (PVar "q")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "renderAuthorityWith") (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt"))) (EVar "q"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString " ")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "s")))))
(DTypeSig true "ppAuthvarName" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")))))
(DFunDef false "ppAuthvarName" ((PVar "ctx") (PVar "cnt") (PVar "cell")) (EBlock (DoLet false false (PVar "key") (EBinOp "+" (EApp (EVar "authvarId") (EVar "cell")) (ELit (LInt 2000000)))) (DoExpr (EMatch (EApp (EApp (EVar "typeNameOf") (EVar "key")) (EUnOp "!" (EVar "ctx"))) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EMatch (EApp (EVar "authvarName") (EVar "cell")) (arm (PCon "Some" (PVar "n")) () (EIf (EApp (EApp (EVar "nameTaken") (EVar "n")) (EUnOp "!" (EVar "ctx"))) (EApp (EApp (EApp (EVar "assignName") (EVar "ctx")) (EVar "cnt")) (EVar "key")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctx")) (EApp (EApp (EApp (EVar "withTypeName") (EVar "key")) (EVar "n")) (EUnOp "!" (EVar "ctx"))))) (DoExpr (EVar "n"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "assignName") (EVar "ctx")) (EVar "cnt")) (EVar "key")))))))))
(DTypeSig true "ppEffArg" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "EffRow") (TyCon "String")))))
(DFunDef false "ppEffArg" ((PVar "ctx") (PVar "cnt") (PVar "r")) (EMatch (EApp (EVar "effrowNorm") (EVar "r")) (arm (PCon "EffRow" (PVar "labels") (PVar "tail")) () (EBlock (DoLet false false (PVar "lbl") (EMatch (EVar "labels") (arm (PList) () (ELit (LString ""))) (arm (PVar "ls") () (EApp (EApp (EVar "renderAtomsWith") (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt"))) (EVar "ls"))))) (DoLet false false (PVar "tailS") (EMatch (EVar "tail") (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "ppEffvarName") (EVar "ctx")) (EVar "cell"))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EMatch (EVar "tail") (arm (PCon "Some" (PVar "cell")) () (EIf (EBinOp "&&" (EApp (EVar "isJoinCell") (EVar "cell")) (EBinOp "==" (EVar "lbl") (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "tailS")) (ELit (LString ")"))) (EApp (EApp (EVar "ppEffArgFmt") (EVar "lbl")) (EVar "tailS")))) (arm (PCon "None") () (EApp (EApp (EVar "ppEffArgFmt") (EVar "lbl")) (EVar "tailS")))))))))
(DTypeSig true "effvarNameKey" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "effvarNameKey" ((PVar "id")) (EBinOp "+" (EVar "id") (ELit (LInt 1000000))))
(DTypeSig true "ppEffvarName" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String"))))
(DFunDef false "ppEffvarName" ((PVar "ctx") (PVar "cell")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "effectNameOf") (EVar "ctx")) (EApp (EVar "effvarId") (EVar "m"))))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))))
(DTypeSig true "ppEffArgFmt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ppEffArgFmt" ((PVar "l") (PVar "t")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "l") (ELit (LString ""))) (EBinOp "==" (EVar "t") (ELit (LString "")))) (ELit (LString "<>")) (EIf (EBinOp "==" (EVar "l") (ELit (LString ""))) (EVar "t") (EIf (EBinOp "==" (EVar "t") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EVar "l")) (ELit (LString ">"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ">"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "ppVar" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "String")))))
(DFunDef false "ppVar" ((PVar "ctx") (PVar "cnt") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") PWild) () (EApp (EApp (EApp (EVar "nameOf") (EVar "ctx")) (EVar "cnt")) (EVar "id"))) (arm (PCon "Link" PWild) () (ELit (LString "_")))))
(DTypeSig true "ppApp" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String")))))))
(DFunDef false "ppApp" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "a") (PVar "b")) (EMatch (EApp (EVar "tupleSpine") (EApp (EApp (EVar "TApp") (EVar "a")) (EVar "b"))) (arm (PCon "Some" (PVar "ts")) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "ts")))) (ELit (LString ")")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sa") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "a"))) (DoLet false false (PVar "sb") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 3))) (EVar "b"))) (DoExpr (EApp (EApp (EVar "wrapIf") (EBinOp ">" (EVar "prec") (ELit (LInt 2)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString "")))))))))
(DTypeSig true "ppFun" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "String"))))))))
(DFunDef false "ppFun" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "a") (PVar "eff") (PVar "b")) (EBlock (DoLet false false (PVar "sa") (EApp (EApp (EApp (EVar "ppDomain") (EVar "ctx")) (EVar "cnt")) (EVar "a"))) (DoLet false false (PVar "se") (EApp (EApp (EApp (EVar "ppEffectPrefix") (EVar "ctx")) (EVar "cnt")) (EApp (EVar "rowFlat") (EVar "eff")))) (DoLet false false (PVar "sb") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 1))) (EVar "b"))) (DoExpr (EApp (EApp (EVar "wrapIf") (EBinOp ">" (EVar "prec") (ELit (LInt 1)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sa"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "se"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "sb"))) (ELit (LString "")))))))
(DTypeSig false "ppDomain" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Mono") (TyCon "String")))))
(DFunDef false "ppDomain" ((PVar "ctx") (PVar "cnt") (PVar "a")) (EMatch (EApp (EVar "normalize") (EVar "a")) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AVar" (PVar "cell")) () (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "typeNameOf") (EBinOp "+" (EApp (EVar "authvarId") (EVar "cell")) (ELit (LInt 2000000)))) (EUnOp "!" (EVar "ctx")))) (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "a")) (EBlock (DoLet false false (PVar "domain") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "abDomain"))) (EApp (EVar "authvarBinder") (EVar "cell"))))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EVar "ppBinderBound") (EVar "ctx")) (EVar "cnt")) (EVar "cell"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppAuthvarName") (EVar "ctx")) (EVar "cnt")) (EVar "cell")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 0))) (EVar "inner")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "bound"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "domain"))) (ELit (LString ")"))))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "a"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2))) (EVar "a")))))
(DTypeSig false "ppBinderBound" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "String")))))
(DFunDef false "ppBinderBound" ((PVar "ctx") (PVar "cnt") (PVar "cell")) (EBlock (DoLet false false (PVar "names") (EUnOp "!" (EVar "ctx"))) (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EVar "names") "tnBounds")) (arm (PCon "Some" (PVar "bound")) ((GBool (EApp (EApp (EDictApp "all") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "abDomain") (ELit (LString ""))))) (EApp (EVar "authvarBinder") (EVar "cell"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ctx")) (ERecordUpdate (EVar "names") ((fa "tnBoundShown" (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EFieldAccess (EVar "names") "tnBoundShown"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString " @")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ppQualTerm") (EVar "ctx")) (EVar "cnt")) (EVar "bound")))) (ELit (LString "")))))) (arm PWild () (ELit (LString "")))))))
(DTypeSig true "effStr" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyCon "String")))
(DFunDef false "effStr" ((PList)) (ELit (LString "")))
(DFunDef false "effStr" ((PVar "labels")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "renderAtoms") (EVar "labels"))) (ELit (LString "> "))))
(DTypeSig true "ppEach" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ppEach" ((PVar "ctx") (PVar "cnt") (PVar "prec") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (EVar "prec")) (EVar "t"))) (DoExpr (EBinOp "::" (EVar "s") (EApp (EVar "go") (EVar "ts")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "wrapIf" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "wrapIf" ((PCon "True") (PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")"))))
(DFunDef false "wrapIf" ((PCon "False") (PVar "s")) (EVar "s"))
(DTypeSig true "ppPredArgsShared" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))
(DFunDef false "ppPredArgsShared" ((PVar "ms")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EApp (EVar "ppEach") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (ELit (LInt 3))) (EVar "ms"))))
(DTypeSig true "tupleHeadTagTc" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "tupleHeadTagTc" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "__tuple")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "__"))))
(DTypeSig true "spineParts" (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "spineParts" ((PVar "t")) (ELetGroup ((lgb "go" (clause ((PVar "t") (PVar "args")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "go") (EVar "a")) (EBinOp "::" (EVar "b") (EVar "args")))) (arm (PVar "other") () (ETuple (EVar "other") (EVar "args"))))))) (EApp (EApp (EVar "go") (EVar "t")) (EListLit))))
(DTypeSig true "tupleSpine" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "tupleSpine" ((PVar "t")) (EMatch (EApp (EVar "spineParts") (EVar "t")) (arm (PTuple (PCon "TCon" (PVar "n") PWild) (PVar "args")) () (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "args")) (ELit (LInt 2))) (EBinOp "==" (EVar "n") (EApp (EVar "tupleHeadTagTc") (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "Some") (EVar "args")) (EVar "None"))) (arm (PTuple (PCon "TRigid" (PVar "n")) (PVar "args")) () (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "args")) (ELit (LInt 2))) (EBinOp "==" (EVar "n") (EApp (EVar "tupleHeadTagTc") (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "Some") (EVar "args")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig true "tupleTagArity" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "tupleTagArity" ((PVar "n")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "__tuple"))) (EVar "n")) (EApp (EApp (EVar "tupleTagArityGo") (EVar "n")) (ELit (LInt 2))) (EVar "None")))
(DTypeSig true "tupleTagArityGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tupleTagArityGo" ((PVar "n") (PVar "k")) (EIf (EBinOp ">" (EVar "k") (ELit (LInt 32))) (EVar "None") (EIf (EBinOp "==" (EApp (EVar "tupleHeadTagTc") (EVar "k")) (EVar "n")) (EApp (EVar "Some") (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EVar "tupleTagArityGo") (EVar "n")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "commaStr" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "commaStr" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (ELit (LString ",")) (EApp (EVar "commaStr") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTypeSig true "ppConName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ppConName" ((PVar "n")) (EMatch (EApp (EVar "tupleTagArity") (EVar "n")) (arm (PCon "Some" (PVar "k")) () (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "commaStr") (EBinOp "-" (EVar "k") (ELit (LInt 1))))) (ELit (LString ")")))) (arm (PCon "None") () (EVar "n"))))
(DTypeSig true "ppMonosShared" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String")))
(DFunDef false "ppMonosShared" ((PVar "ms")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EApp (EVar "ppEachShared") (EVar "ctx")) (EVar "cnt")) (EVar "ms"))))))
(DTypeSig true "ppEachShared" (TyFun (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ppEachShared" ((PVar "ctx") (PVar "cnt") (PVar "ms")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "ppGo") (EVar "ctx")) (EVar "cnt")) (ELit (LInt 2)))) (EVar "ms")))
(DTypeSig true "ppTy" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTy" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EApp (EVar "ppConName") (EVar "n")))
(DFunDef false "ppTy" ((PCon "TyVar" (PVar "n"))) (EVar "n"))
(DFunDef false "ppTy" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ppTyAtom") (EVar "b")))) (ELit (LString ""))))
(DFunDef false "ppTy" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppTyFunArg") (EVar "a")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "b")))) (ELit (LString ""))))
(DFunDef false "ppTy" ((PCon "TyTuple" (PVar "ts"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppTy")) (EVar "ts")))) (ELit (LString ")"))))
(DFunDef false "ppTy" ((PCon "TyEffect" (PVar "effs") (PVar "tail") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "effs")) (EVar "tail")))) (ELit (LString "> "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ""))))
(DFunDef false "ppTy" ((PCon "TyRow" (PList) (PCons (PVar "a") (PCons (PVar "b") (PVar "rest"))) PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "rest")))))) (ELit (LString ")"))))
(DFunDef false "ppTy" ((PCon "TyRow" (PVar "effs") (PVar "tail") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ppEffInsideTy") (EVar "effs")) (EVar "tail")))) (ELit (LString ">"))))
(DFunDef false "ppTy" ((PCon "TyAuth" (PVar "ps") PWild)) (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EVar "ps")))
(DFunDef false "ppTy" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppConstraints") (EVar "cs")))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ""))))
(DFunDef false "ppTy" ((PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "binderDomainSurface") (EVar "d")))) (ELit (LString ")"))))
(DFunDef false "ppTy" ((PCon "TyQual" (PVar "t") (PVar "ns") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "ppTyAtom") (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ns")))) (ELit (LString ""))))
(DTypeSig true "ppEffInsideTy" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "ppEffInsideTy" ((PVar "effs") (PVar "tails")) (EBlock (DoLet false false (PVar "labs") (EApp (EApp (EMethodRef "map") (EVar "ppEffAtomTy")) (EVar "effs"))) (DoExpr (EMatch (EVar "tails") (arm (PList) () (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labs"))) (arm PWild () (EBlock (DoLet false false (PVar "tls") (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails"))) (DoExpr (EMatch (EVar "effs") (arm (PList) () (EVar "tls")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labs")))) (ELit (LString " | "))) (EApp (EVar "$core.display") (EVar "tls"))) (ELit (LString ""))))))))))))
(DTypeSig true "ppEffAtomTy" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "ppEffAtomTy" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStr")) (EVar "a")))
(DTypeSig true "ppConstraints" (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "String")))
(DFunDef false "ppConstraints" ((PList (PVar "c"))) (EApp (EVar "ppConstraint") (EVar "c")))
(DFunDef false "ppConstraints" ((PVar "cs")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "ppConstraint")) (EVar "cs")))) (ELit (LString ")"))))
(DTypeSig true "ppTyFunArg" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTyFunArg" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "ppTyFunArg" ((PVar "t")) (EApp (EVar "ppTy") (EVar "t")))
(DTypeSig true "ppTyAtom" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "ppTyAtom" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "ppTyAtom" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b")))) (ELit (LString ")"))))
(DFunDef false "ppTyAtom" ((PAs "t" (PCon "TyQual" PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "ppTy") (EVar "t")))) (ELit (LString ")"))))
(DFunDef false "ppTyAtom" ((PVar "t")) (EApp (EVar "ppTy") (EVar "t")))
(DTypeSig true "ppConstraint" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "ppConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PList))) false)) (EVar "iface"))
(DFunDef false "ppConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iface")) (rf "constraintArgs" (PVar "tys"))) false)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "tys"))))) (ELit (LString ""))))
