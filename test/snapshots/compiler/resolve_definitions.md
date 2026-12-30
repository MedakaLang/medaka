# META
source_lines=682
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_definitions.mdk - whether each name of a group is
-- defined once and whole: duplicate, split and orphaned definitions, clauses of
-- different arity, and a pattern that binds a name twice.  These checks read the
-- declarations alone, never an `Env`.

import frontend.ast.{
  patBindings, declBinderNames, Loc(..), declNameLoc, orElseLoc, writtenLoc,
  Ty(..), Pat(..), RecPatField(..), implMethodName, noDeclLoc, FunClause(..),
  LetBind(..), Expr(..), MethodDefault(..), IfaceMethod(..), ImplMethod(..),
  Decl(..), ExternDecl(..)
}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omHasKey, omLookup, omFromNames, omKeys
}
import frontend.ast_walk.{firstExprLoc}
import list.{groupBy}
import support.util.{
  contains, listLen, reverseL, filterList, dedup, dedupBy, isEmptyL,
  preludeModuleId
}
import frontend.visibility.{
  dataRecordNames, effectNames, ctorNames, interfaceList
}
import frontend.name_scope.{NameRung(..), NameScope, scopeCollisions}
import frontend.resolve_builtins.{primitiveTypes, primitiveConstructors}
import frontend.resolve_error.{ResError(..)}
import frontend.resolve_suggest.{sugQueryOf, bestOfNames}

-- ── pat_bindings ──────────────────────────────────────────────────────────
export
patsBindings : List Pat -> List String
patsBindings ps = flatMap patBindings ps

-- Non-linearity check for a group of binders introduced TOGETHER — a single
-- match/let/do pattern (`(x, x)`, `Pair x x`) or a parameter list (`f x x`,
-- `x x => …`).  The language binds each variable exactly once; a repeat is not
-- shadowing (these binders share one scope) but a silent drop — `(x, x)` binds
-- only the FIRST component → runtime garbage.  `findDups` yields each repeated
-- name once per repeat, and the error is at that repeat's name, or at the
-- enclosing clause/expr span `loc` where the binder has no place.  `kind` is the
-- group's noun phrase ("pattern" / "parameter list").
export
patGroupDupErrors : Option Loc -> String -> List Pat -> List ResError
patGroupDupErrors loc kind ps = match findDups [] (patsBindings ps)
  [] => []
  _ =>
    map
      ((n, at) => DuplicateBinder kind n (orElseLoc at loc))
      (repeatedBinders omEmpty (flatMap binderPlaces ps))

-- The binders of a group whose name an earlier one binds, in order.
repeatedBinders : OrdMap Unit ->
  List (String, Option Loc) ->
  List (String, Option Loc)
repeatedBinders _ [] = []
repeatedBinders seen ((n, at) :: rest)
  | omHasKey n seen = (n, at) :: repeatedBinders seen rest
  | otherwise = repeatedBinders (omInsert n () seen) rest

-- The names a pattern binds, in `patBindings` order, each where it is written.
binderPlaces : Pat -> List (String, Option Loc)
binderPlaces (PVar x loc _) = [(x, writtenLoc loc)]
binderPlaces (PAs x loc _ p) = (x, writtenLoc loc) :: binderPlaces p
binderPlaces (PCon _ _ ps | PTuple ps | PList ps) = flatMap binderPlaces ps
binderPlaces (PCons h t) = binderPlaces h ++ binderPlaces t
binderPlaces (POr (p :: _) | PAnn p _ | PLoc _ p) = binderPlaces p
binderPlaces (PRec _ _ fields _) = flatMap fieldBinderPlaces fields
binderPlaces (PWild | PLit _ | PRng _ _ _ | POr []) = []

fieldBinderPlaces : RecPatField -> List (String, Option Loc)
fieldBinderPlaces (RecPatField n l _ None) = [(n, writtenLoc l)]
fieldBinderPlaces (RecPatField _ _ _ (Some p)) = binderPlaces p

-- coalesceClauses merges only adjacent clauses, so a function whose clauses a
-- sibling binding interrupts reaches here as two LetBinds of one name.  Flags
-- each later LetBind of a name already seen in the group, function or value
-- (clauses merged into one LetBind are letBindDupErrors' concern).
export
splitFunctionGroupErrors : Option Loc -> List LetBind -> List ResError
splitFunctionGroupErrors cur binds =
  reopenedGroupErrors
      (map
        (b => match b
          LetBind n clauses _ _ => (n, orElseLoc (firstClauseLoc clauses) cur))
        binds)
    |> map (asValueDuplicate (valueBindNames binds))

valueBindNames : List LetBind -> List String
valueBindNames binds =
  flatMap
    (b => match b
      LetBind n ((FunClause [] _) :: _) _ _ => [n]
      _ => [])
    binds

-- A name with no parameters has one clause, so no grouping of clauses repairs a
-- second one: the finding is the duplicate, not the gap.
asValueDuplicate : List String -> ResError -> ResError
asValueDuplicate values (DuplicateBinding n loc)
  | elem n values = DuplicateValueBinding n loc
asValueDuplicate _ err = err

firstClauseLoc : List FunClause -> Option Loc
firstClauseLoc ((FunClause _ body) :: _) = firstExprLoc body
firstClauseLoc [] = None

-- One entry per run of clauses, in source order: a later entry of a name already
-- seen is a clause group another one interrupts.
reopenedGroupErrors : List (String, Option Loc) -> List ResError
reopenedGroupErrors runs = go omEmpty runs
  where
    go _ [] = []
    go seen ((n, loc) :: rest)
      | omHasKey n seen = DuplicateBinding n loc :: go seen rest
      | otherwise = go (omInsert n () seen) rest

-- The members of an interface or an impl whose clauses another member's
-- interrupt, a second signature of one interface member, and a default of a
-- member with no signature.  `mergeIfaceMethods` (desugar.mdk) leaves the first
-- two kinds apart; an impl holds one entry per clause.  A second clause of an impl's
-- member with no parameters is a duplicate wherever it stands (`memberClauseErrors`).
export
splitMemberErrors : Decl -> List ResError
splitMemberErrors (DAttrib _ d) = splitMemberErrors d
splitMemberErrors (DInterface { name, methods, ... }) =
  repeatedSignatureErrors methods
    ++ unsignedDefaultErrors name methods
    ++ reopenedGroupErrors
      (filterMap
        (m => match m
          IfaceMethod n _ (Some _) loc => Some (n, loc)
          IfaceMethod _ _ None _ => None)
        methods)
splitMemberErrors (DImpl { methods, ... }) =
  reopenedGroupErrors
    (filterMap
      (run => match run
        (ImplMethod n (_ :: _) body) :: _ => Some (n, firstExprLoc body)
        _ => None)
      (groupBy sameMember methods))
splitMemberErrors _ = []

sameMember : ImplMethod -> ImplMethod -> Bool
sameMember (ImplMethod a _ _) (ImplMethod b _ _) = a == b

-- One error per member of [iface] that has a default and no signature.  The
-- parser gives a default clause the type `_` and `mergeIfaceMethods` replaces it
-- with the member's signature, so a member none of whose entries has another
-- type was never given one.
unsignedDefaultErrors : String -> List IfaceMethod -> List ResError
unsignedDefaultErrors iface methods =
  let signed = omFromNames (filterMap signedMember methods) omEmpty
  map
    ((n, loc) => DefaultWithoutSignature n iface loc)
    (dedupBy
      fst
      (filterMap
        (m => match m
          IfaceMethod n (TyVar "_") (Some _) loc =>
            if omHasKey n signed then None else Some (n, loc)
          _ => None)
        methods))

signedMember : IfaceMethod -> Option String
signedMember (IfaceMethod _ (TyVar "_") _ _) = None
signedMember (IfaceMethod n _ _ _) = Some n

repeatedSignatureErrors : List IfaceMethod -> List ResError
repeatedSignatureErrors methods = go omEmpty methods
  where
    go _ [] = []
    go seen ((IfaceMethod _ (TyVar "_") _ _) :: rest) = go seen rest
    go seen ((IfaceMethod n _ _ loc) :: rest) = match omLookup n seen
      Some first => DuplicateSignature n loc first :: go seen rest
      None => go (omInsert n loc seen) rest

-- A let/where binding whose clause run includes a NULLARY clause (`y = e`, no
-- params) yet has >1 clause is a duplicate value binding — the exact analog of
-- the top-level `int = 4` / `int = 5` case (coalesceClauses merged `y = 1` /
-- `y = 2` into one multi-clause LetBind).  A value binding admits exactly one
-- clause; the extras silently last-win → runtime garbage.  Multi-clause
-- FUNCTIONS (every clause carries >=1 pattern → no nullary clause) are exempt.
-- Flags every clause after the first; loc = that clause's body span.
export
letBindDupErrors : Option Loc -> String -> List FunClause -> List ResError
letBindDupErrors cur n clauses =
  if hasNullaryClause clauses then dupClauseTail cur n False clauses else []

hasNullaryClause : List FunClause -> Bool
hasNullaryClause [] = False
hasNullaryClause ((FunClause ps _) :: rest) =
  isEmptyL ps || hasNullaryClause rest

dupClauseTail : Option Loc -> String -> Bool -> List FunClause -> List ResError
dupClauseTail cur n seen0 xs0 = go seen0 xs0
  where
    go _ [] = []
    go seen ((FunClause _ body) :: rest) =
      whenL seen [DuplicateValueBinding n (orElseLoc (firstExprLoc body) cur)]
        ++ go True rest

-- Each extern a module declares, attributed or not, with its declaration's place.
externSites : List Decl -> List (String, Option Loc)
externSites decls = flatMap site decls
  where
    site (DExtern d) = [(d.edName, Some d.edLoc)]
    site (DAttrib _ d) = site d
    site _ = []

export
whenL : Bool -> List a -> List a
whenL True xs = xs
whenL False _ = []

-- name extractors for the three ResError kinds combined in buildErrors — each
-- is only ever applied to a list its OWN producer built, so the wildcard arm
-- (unreachable in practice) just needs to typecheck.
export
dvbName : ResError -> String
dvbName (DuplicateValueBinding n _) = n
dvbName _ = ""

export
dupSigName : ResError -> String
dupSigName (DuplicateSignature n _ _) = n
dupSigName _ = ""

export
dbName : ResError -> String
dbName (DuplicateBinding n _) = n
dbName (DuplicateValueBinding n _) = n
dbName _ = ""

-- drop entries whose name (per `nameOf`) is in `names`
export
filterOutNamesIn : List String ->
  (ResError -> String) ->
  List ResError ->
  List ResError
filterOutNamesIn names nameOf errs =
  filterList (e => not (contains (nameOf e) names)) errs

-- S-2 root check: a top-level name with >=2 of its OWN `DTypeSig` entries
-- (anywhere in the file, contiguous or not) is unambiguously two definitions,
-- never one legitimate multi-clause function — a real multi-clause function
-- (`fib 0 = 0` / `fib 1 = 1` / `fib n = …`) has exactly ONE signature shared
-- by all its clauses.  Flags every occurrence from the 2nd onward, keeping
-- the loc of the FIRST occurrence to name in the message.
--
-- Two same-named clause groups without a signature (`greet name = "a"` …
-- `greet name = "b"`) read as one group whose later clause is redundant, which is
-- the warning `W-UNREACHABLE-CLAUSE` (`compiler/frontend/exhaust.mdk`).
export
dupSignatureErrors : List Decl -> List ResError
dupSignatureErrors prog = dupSigGo prog omEmpty

dupSigGo : List Decl -> OrdMap (Option Loc) -> List ResError
dupSigGo [] _ = []
dupSigGo (d :: rest) seen = match dupSigOf d
  Some (n, loc) => match omLookup n seen
    Some earlierLoc => DuplicateSignature n loc earlierLoc :: dupSigGo rest seen
    None => dupSigGo rest (omInsert n loc seen)
  None => dupSigGo rest seen

-- (name, loc) for a top-level DTypeSig; None for any other decl.
dupSigOf : Decl -> Option (String, Option Loc)
dupSigOf (DAttrib _ d) = dupSigOf d
dupSigOf (DTypeSig _ n _ site) = Some (n, Some site)
dupSigOf _ = None

-- A top-level signature must name a value the same module binds: a clause run,
-- a `let rec` group member, or an extern.  Interface and impl member
-- signatures live inside their `DInterface`/`DImpl` and are never seen here.
-- The did-you-mean candidates are the module's bindings that carry no
-- signature, since a misspelling leaves exactly one such name on each side.
export
orphanSignatureErrors : List Decl -> List ResError
orphanSignatureErrors prog =
  let sigs = flatMap sigEntryOf prog
  let bound = omFromNames (flatMap valueBinderNames prog) omEmpty
  let signed = omFromNames (map fst sigs) omEmpty
  let unsigned = filter (n => not (omHasKey n signed)) (omKeys bound)
  flatMap (orphanSigError bound unsigned) sigs

sigEntryOf : Decl -> List (String, Option Loc)
sigEntryOf d = match dupSigOf d
  Some entry => [entry]
  None => []

valueBinderNames : Decl -> List String
valueBinderNames (DAttrib _ d) = valueBinderNames d
valueBinderNames (DExtern (ExternDecl { edName = n, ... })) = [n]
valueBinderNames d = declBinderNames d

orphanSigError : OrdMap Unit ->
  List String ->
  (String, Option Loc) ->
  List ResError
orphanSigError bound unsigned (n, loc)
  | omHasKey n bound = []
  | stringLength n < 3 = [OrphanSignature n loc None]
  | otherwise = [OrphanSignature n loc (bestOfNames (sugQueryOf n) unsigned)]

-- A nullary top-level VALUE binding (`x = e`, zero params) admits EXACTLY ONE
-- clause: there is no argument to discriminate on, so a second same-named
-- definition silently last-wins at eval → runtime garbage (`intToString: not an
-- Int`).  Flag the 2nd (and later) occurrence.  A multi-clause FUNCTION
-- (`f Red = 1` / `f Green = 2`) is NOT flagged: every clause carries >=1
-- pattern, so `isNullary` is False and the run stays clean.  Runs on the same
-- post-desugar decl list as contiguityErrors; DTypeSig is transparent (a
-- signature between `int : Int` and `int = 4` does not break the run), any other
-- decl (or a differently-named DFunDef) starts a fresh run.
export
dupValueBindingErrors : List Decl -> List ResError
dupValueBindingErrors prog = dupValGo None False prog

-- run = Some name of the current contiguous same-name DFunDef run; sawNullary =
-- a nullary clause has already appeared in that run.
dupValGo : Option String -> Bool -> List Decl -> List ResError
dupValGo _ _ [] = []
dupValGo run sawNullary (d :: rest)
  | isTransparentDecl d = dupValGo run sawNullary rest
  | otherwise = match dupValClause d
    Some (n, isNull, body) =>
      let continuing = run == Some n
      let dup = continuing && (sawNullary || isNull)
      let errs =
        if dup then [DuplicateValueBinding n (firstExprLoc body)] else []
      let sawNullary2 = continuing && sawNullary || isNull
      errs ++ dupValGo (Some n) sawNullary2 rest
    None => dupValGo None False rest

-- (name, isNullary, body) for a single-clause top-level value/function def;
-- None for any decl that is not a DFunDef (starts a fresh run).
dupValClause : Decl -> Option (String, Bool, Expr)
dupValClause (DAttrib _ d) = dupValClause d
dupValClause (DFunDef _ n ps body _ _) = Some (n, isEmptyL ps, body)
dupValClause _ = None

valueDeclName : Decl -> List String
valueDeclName d = match dupValClause d
  Some (n, True, _) => [n]
  _ => []

-- a transparent decl (DTypeSig) is skipped entirely by the contiguity walk
isTransparentDecl : Decl -> Bool
isTransparentDecl (DAttrib _ d) = isTransparentDecl d
isTransparentDecl (DTypeSig _ _ _ _) = True
isTransparentDecl _ = False

-- The one arity rule: every clause of a group takes the same number of
-- parameters (Haskell 2010 4.4.3.1).  Input is one (arity, loc) per clause in
-- source order; the result is the first clause whose arity differs from the
-- group's first, reported once at that clause.  An eta-reduced single clause
-- and any all-equal group (zero included) pass.
export
clauseArityErrors : String -> List (Int, Option Loc) -> List ResError
clauseArityErrors _ [] = []
clauseArityErrors n ((a, _) :: rest) = against rest
  where
    against [] = []
    against ((b, l) :: more)
      | b == a = against more
      | otherwise = [ClauseArityMismatch n a b l]

export
funClauseArity : Option Loc -> FunClause -> (Int, Option Loc)
funClauseArity cur (FunClause ps body) =
  (listLen ps, orElseLoc (firstExprLoc body) cur)

-- Top-level clause runs (contiguous same-name DFunDef/DLetGroup clauses,
-- DTypeSig transparent), the same grouping `dupValueBindingErrors` uses.
export
topClauseArityErrors : List Decl -> List ResError
topClauseArityErrors prog = topArityGo "" [] prog

-- run = the current run's name ("" before the first), acc = its clauses so far,
-- newest first.
topArityGo : String -> List (Int, Option Loc) -> List Decl -> List ResError
topArityGo run acc [] = clauseArityErrors run (reverseL acc)
topArityGo run acc (d :: rest)
  | isTransparentDecl d = topArityGo run acc rest
  | otherwise = match topArityClauses d
    [] => clauseArityErrors run (reverseL acc) ++ topArityGo "" [] rest
    entries => topArityEntries run acc entries rest

topArityEntries : String ->
  List (Int, Option Loc) ->
  List (String, (Int, Option Loc)) ->
  List Decl ->
  List ResError
topArityEntries run acc [] rest = topArityGo run acc rest
topArityEntries run acc ((n, entry) :: more) rest
  | run == n = topArityEntries run (entry :: acc) more rest
  | otherwise =
    clauseArityErrors run (reverseL acc) ++ topArityEntries n [entry] more rest

-- The clause's own name token; the body's first span when the parse was unlocated.
siteOrBody : Loc -> Expr -> Option Loc
siteOrBody site body
  | site == noDeclLoc = firstExprLoc body
  | otherwise = Some site

-- Every clause a declaration contributes to a named function: one for a
-- DFunDef, one per clause of each bind of a DLetGroup (`let rec f ...`), none
-- for any other decl.
topArityClauses : Decl -> List (String, (Int, Option Loc))
topArityClauses (DAttrib _ d) = topArityClauses d
topArityClauses (DFunDef _ n ps body site _) =
  [(n, (listLen ps, siteOrBody site body))]
topArityClauses (DLetGroup _ binds) = flatMap letBindArityClauses binds
topArityClauses _ = []

letBindArityClauses : LetBind -> List (String, (Int, Option Loc))
letBindArityClauses (LetBind n clauses site _) =
  map
    (c => match c
      FunClause ps body => (n, (listLen ps, siteOrBody site body)))
    clauses

-- Impl methods and interface defaults: one arity, and one clause when it is zero.
export
declClauseArityErrors : Decl -> List ResError
declClauseArityErrors (DAttrib _ d) = declClauseArityErrors d
declClauseArityErrors (DImpl { methods, ... }) = implArityErrors methods
declClauseArityErrors (DInterface { methods, ... }) =
  flatMap ifaceDefaultArityErrors methods
declClauseArityErrors _ = []

implArityErrors : List ImplMethod -> List ResError
implArityErrors ms =
  let arities = implClauseArities ms
  flatMap
    (n => memberClauseErrors n (optionOr [] (omLookup n arities)))
    (dedup (map implMethodName ms))

-- Each method's clauses in source order.
implClauseArities : List ImplMethod -> OrdMap (List (Int, Option Loc))
implClauseArities ms =
  fold
    (acc (ImplMethod m ps body) =>
      omInsert
        m
        ((listLen ps, firstExprLoc body) :: optionOr [] (omLookup m acc))
        acc)
    omEmpty
    (reverseL ms)

ifaceDefaultArityErrors : IfaceMethod -> List ResError
ifaceDefaultArityErrors (IfaceMethod n _ (Some (MethodDefault cs)) mloc) =
  memberClauseErrors n (map (funClauseArity mloc) cs)
ifaceDefaultArityErrors _ = []

-- A clause with no parameters after another leaves nothing to choose between them.
memberClauseErrors : String -> List (Int, Option Loc) -> List ResError
memberClauseErrors n (clauses@((0, _) :: rest)) =
  map (c => DuplicateValueBinding n (snd c)) (filterList (c => fst c == 0) rest)
    ++ clauseArityErrors n clauses
memberClauseErrors n clauses = clauseArityErrors n clauses

-- Phase 148: the clauses of a top-level value binding must be contiguous.  Two
-- same-named DFunDef/DLetGroup clause-runs separated by an intervening clause-body
-- decl are silently coalesced into one multi-clause function; flag the gap.
-- Type signatures between clauses do not interrupt a run.
export
contiguityErrors : List Decl -> List ResError
contiguityErrors prog = contigGo 0 omEmpty prog

-- The previous non-signature declaration is the only one whose clauses can
-- continue here. Compare every member of a group against the same prior map.
contigGo : Int -> OrdMap Int -> List Decl -> List ResError
contigGo _ _ [] = []
contigGo position seen (d :: rest)
  | isTransparentDecl d = contigGo position seen rest
  | otherwise =
    let names = declBinderNames d
    let reopened n = match omLookup n seen
      None => False
      Some previous => previous + 1 /= position
    let repeated = filterList reopened names
    let errs = match repeated
      [] => []
      ns =>
        let loc = declLoc d
        map
          (n => asValueDuplicate (valueDeclName d) (DuplicateBinding n loc))
          ns
    let updated = fold (m n => omInsert n position m) seen names
    errs ++ contigGo (position + 1) updated rest

-- declLoc: the first ELoc span found in a pre-order walk of a decl's body
-- (walks the body via mapExpr to grab the
-- first ELoc).  DFunDef only; other decls have no body span → None.
export
declLoc : Decl -> Option Loc
declLoc (DAttrib _ d) = declLoc d
declLoc (DFunDef _ _ _ body _ _) = firstExprLoc body
declLoc _ = None

export
externWithBodyErrors : List String -> List Decl -> List ResError
externWithBodyErrors [] _ = []
externWithBodyErrors externs prog = filterMap bodyError prog
  where
    names = omFromNames externs omEmpty
    bodyError (DFunDef _ n _ _ site _) =
      if omHasKey n names then Some (ExternWithBody n (Some site)) else None
    bodyError (DAttrib _ d) = bodyError d
    bodyError _ = None

-- A program's own type may shadow a prelude type (#3465): the resolver and
-- the typechecker give a module's declaration precedence over the prelude's
-- (`name_scope.namespaceBinding`), so only a builtin head, which no declaration defines,
-- and a second declaration in the program itself clash.  Constructors and
-- interfaces are still reserved against the prelude: a constructor is keyed
-- by its spelling downstream (#3471), and shadowing covers types only (an
-- interface is out of #3465's scope).  Each report is located at the
-- declaration's name; a constructor's report at its type's name, since a
-- variant carries no span of its own.  The prelude itself reserves nothing.
export
duplicateErrors : String -> List Decl -> List Decl -> List ResError
duplicateErrors modId preludeDecls prog =
  let seed = modId /= preludeModuleId
  let types = namedLocs dataRecordNames prog
  let ctors = namedLocs ctorNames prog
  let ifaces = namedLocs (ds => map fst (interfaceList ds)) prog
  let preludeIfaces = whenL seed (map fst (interfaceList preludeDecls))
  -- `IO` in a row is shorthand for the host's labels, never one label
  let effects = namedLocs effectNames prog
  let preludeCtors = whenL seed (ctorNames preludeDecls)
  reservedClashes "built-in effect label" ["IO"] effects
    ++ ownDups "effect" (unreserved ["IO"] effects) omEmpty
    ++ reservedClashes "built-in type" primitiveTypes types
    ++ ownDups "type" (unreserved primitiveTypes types) omEmpty
    ++ reservedClashes "built-in constructor" primitiveConstructors ctors
    ++ reservedClashes "prelude constructor" preludeCtors ctors
    ++ ownDups
      "constructor"
      (unreserved (primitiveConstructors ++ preludeCtors) ctors)
      omEmpty
    ++ reservedClashes "prelude interface" preludeIfaces ifaces
    ++ ownDups "interface" (unreserved preludeIfaces ifaces) omEmpty
    ++ ownDups "extern" (externSites prog) omEmpty
    ++ ifaceMethodCollisions prog

-- Every declaration of a name in [reserved], as a [kind] clash.
reservedClashes : String ->
  List String ->
  List (String, Option Loc) ->
  List ResError
reservedClashes kind reserved named =
  let reservedSet = omFromNames reserved omEmpty
  flatMap
    ((n, l) =>
      if omHasKey n reservedSet then [DuplicateDefinition kind n l] else [])
    named

-- The declarations of [named] that no name in [reserved] clashes with: a
-- reserved name is refused at each of its declarations, so a second one is not
-- also a repeat of the first.
unreserved : List String ->
  List (String, Option Loc) ->
  List (String, Option Loc)
unreserved reserved named =
  let reservedSet = omFromNames reserved omEmpty
  filter (declared => not (omHasKey (fst declared) reservedSet)) named

-- Every second declaration of a name the program declares twice.
ownDups : String -> List (String, Option Loc) -> OrdMap Unit -> List ResError
ownDups _ [] _ = []
ownDups kind ((n, l) :: rest) seen
  | omHasKey n seen = DuplicateDefinition kind n l :: ownDups kind rest seen
  | otherwise = ownDups kind rest (omInsert n () seen)

-- The names [names] extracts from each declaration, each at that
-- declaration's name span (an attribute's wrapped declaration included).
namedLocs : (List Decl -> List String) -> List Decl -> List (String, Option Loc)
namedLocs names decls =
  flatMap (d => map (n => (n, declNameLoc d)) (names [d])) decls

-- Two `interface`s of one module that declare the same method name are refused at
-- the declaration, though impls at disjoint receivers would run: implementation
-- selection is keyed by interface identity, and a shared method name gives it a
-- candidate set that depends on declaration order.
--
-- Only the module's own declarations are read.  A prelude method of the same name is
-- shadowed, not a collision (docs/spec/SHADOW-SEMANTICS.md S1-PRELUDE;
-- `test/iface_order_fixtures/control-prelude-method-name-shadow-accepted/`), and two
-- interfaces of different modules are the importer's to tell apart.
ifaceMethodCollisions : List Decl -> List ResError
ifaceMethodCollisions prog =
  ifaceMethodCollisionsGo omEmpty (ownInterfaceMethodSpans prog)

-- `seen` maps a method name to the FIRST interface that declared it, and is
-- extended only AFTER an interface's own methods have been checked against it —
-- so a method name repeated WITHIN one interface is not reported here. That shape
-- is a different (and today unchecked) defect; folding it in silently would be a
-- third narrowing nobody scoped.
ifaceMethodCollisionsGo : OrdMap String ->
  List (String, List (String, Option Loc)) ->
  List ResError
ifaceMethodCollisionsGo _ [] = []
ifaceMethodCollisionsGo seen ((iname, ms) :: rest) =
  ifaceMethodErrs iname seen ms
    ++ ifaceMethodCollisionsGo (addIfaceMethods iname (map fst ms) seen) rest

-- Each report is located at the later declaration of the method.
ifaceMethodErrs : String ->
  OrdMap String ->
  List (String, Option Loc) ->
  List ResError
ifaceMethodErrs iname seen ms0 = go ms0
  where
    go [] = []
    go ((m, loc) :: rest) = match omLookup m seen
      Some prev => DuplicateInterfaceMethod m prev iname loc :: go rest
      None => go rest

-- first declarer wins, so a name colliding three ways names the SAME first
-- interface in both reports rather than chaining.
addIfaceMethods : String -> List String -> OrdMap String -> OrdMap String
addIfaceMethods _ [] seen = seen
addIfaceMethods iname (m :: rest) seen
  | omHasKey m seen = addIfaceMethods iname rest seen
  | otherwise = addIfaceMethods iname rest (omInsert m iname seen)

-- An interface method and a top-level binding of one name in one module, at
-- the later declaration (`frontend/name_scope.mdk`, two declarations at the
-- module's own rung).  Imports never enter, so the single-file path reports it
-- too.  The interface named is the first in source order to declare the method.
export
methodValueCollisions : NameScope -> List Decl -> List ResError
methodValueCollisions scope prog = match scopeCollisions scope
  [] => []
  collisions =>
    let ifaces = ownInterfaceMethods prog
    let methodClash c = match c.ncRungs
      (RungOwn, RungOwn) =>
        map
          (i => DuplicateMethodValue c.ncName i c.ncLoc)
          (firstDeclaringIface c.ncName ifaces)
      _ => None
    filterMap methodClash collisions

firstDeclaringIface : String -> List (String, List String) -> Option String
firstDeclaringIface m ifaces = map fst (find (i => contains m (snd i)) ifaces)

-- Each interface of [prog] with the methods it declares, in source order.
ownInterfaceMethods : List Decl -> List (String, List String)
ownInterfaceMethods prog =
  map ((n, ms) => (n, map fst ms)) (ownInterfaceMethodSpans prog)

-- `ownInterfaceMethods` with each method's span, else its interface name's: a
-- method parsed without a span still reports at a real declaration.
ownInterfaceMethodSpans : List Decl -> List (String, List (String, Option Loc))
ownInterfaceMethodSpans [] = []
ownInterfaceMethodSpans ((DInterface { name = n, methods, ifaceNameLoc, ... }) :: rest) =
  (n, map (methodSpan ifaceNameLoc) methods) :: ownInterfaceMethodSpans rest
ownInterfaceMethodSpans (_ :: rest) = ownInterfaceMethodSpans rest

methodSpan : Option Loc -> IfaceMethod -> (String, Option Loc)
methodSpan nameLoc (IfaceMethod m _ _ loc) = (m, orElse loc nameLoc)

-- names that are already present when declared (order-sensitive, like add_unique).
--
-- `seen` is an OrdMap-backed SET, not a growing `List` scanned by `contains`: the
-- membership test is the only thing this walk does per element, and as a list it was
-- O(elements²) — once per constructor on a wide `data` decl (#906, the `match:resolve`
-- ledger row) and once per interface on a many-interface file (#954, `manyifaces:resolve`),
-- both climbing toward the 4.0 quadratic ratio on the perf gate's op-count arm. Keyed
-- into an OrdMap the walk is O(elements log elements) with BYTE-IDENTICAL output: the
-- yielded duplicates and their order are unchanged (each already-present name emitted
-- once, in input order), only the internal membership structure differs.
export
findDups : List String -> List String -> List String
findDups seen names = findDupsGo (omFromNames seen omEmpty) names

findDupsGo : OrdMap Unit -> List String -> List String
findDupsGo _ [] = []
findDupsGo seen (n :: rest)
  | omHasKey n seen = n :: findDupsGo seen rest
  | otherwise = findDupsGo (omInsert n () seen) rest
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "patBindings" false) (mem "declBinderNames" false) (mem "Loc" true) (mem "declNameLoc" false) (mem "orElseLoc" false) (mem "writtenLoc" false) (mem "Ty" true) (mem "Pat" true) (mem "RecPatField" true) (mem "implMethodName" false) (mem "noDeclLoc" false) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Decl" true) (mem "ExternDecl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "reverseL" false) (mem "filterList" false) (mem "dedup" false) (mem "dedupBy" false) (mem "isEmptyL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "dataRecordNames" false) (mem "effectNames" false) (mem "ctorNames" false) (mem "interfaceList" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameRung" true) (mem "NameScope" false) (mem "scopeCollisions" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "primitiveTypes" false) (mem "primitiveConstructors" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "sugQueryOf" false) (mem "bestOfNames" false))))
(DTypeSig true "patsBindings" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patsBindings" ((PVar "ps")) (EApp (EApp (EVar "flatMap") (EVar "patBindings")) (EVar "ps")))
(DTypeSig true "patGroupDupErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "patGroupDupErrors" ((PVar "loc") (PVar "kind") (PVar "ps")) (EMatch (EApp (EApp (EVar "findDups") (EListLit)) (EApp (EVar "patsBindings") (EVar "ps"))) (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "at"))) (EApp (EApp (EApp (EVar "DuplicateBinder") (EVar "kind")) (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EVar "loc"))))) (EApp (EApp (EVar "repeatedBinders") (EVar "omEmpty")) (EApp (EApp (EVar "flatMap") (EVar "binderPlaces")) (EVar "ps")))))))
(DTypeSig false "repeatedBinders" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "repeatedBinders" (PWild (PList)) (EListLit))
(DFunDef false "repeatedBinders" ((PVar "seen") (PCons (PTuple (PVar "n") (PVar "at")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (ETuple (EVar "n") (EVar "at")) (EApp (EApp (EVar "repeatedBinders") (EVar "seen")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "repeatedBinders") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binderPlaces" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "binderPlaces" ((PCon "PVar" (PVar "x") (PVar "loc") PWild)) (EListLit (ETuple (EVar "x") (EApp (EVar "writtenLoc") (EVar "loc")))))
(DFunDef false "binderPlaces" ((PCon "PAs" (PVar "x") (PVar "loc") PWild (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "writtenLoc") (EVar "loc"))) (EApp (EVar "binderPlaces") (EVar "p"))))
(DFunDef false "binderPlaces" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")))) (EApp (EApp (EVar "flatMap") (EVar "binderPlaces")) (EVar "ps")))
(DFunDef false "binderPlaces" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "++" (EApp (EVar "binderPlaces") (EVar "h")) (EApp (EVar "binderPlaces") (EVar "t"))))
(DFunDef false "binderPlaces" ((POr (PCon "POr" (PCons (PVar "p") PWild)) (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "binderPlaces") (EVar "p")))
(DFunDef false "binderPlaces" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EVar "flatMap") (EVar "fieldBinderPlaces")) (EVar "fields")))
(DFunDef false "binderPlaces" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList)))) (EListLit))
(DTypeSig false "fieldBinderPlaces" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "fieldBinderPlaces" ((PCon "RecPatField" (PVar "n") (PVar "l") PWild (PCon "None"))) (EListLit (ETuple (EVar "n") (EApp (EVar "writtenLoc") (EVar "l")))))
(DFunDef false "fieldBinderPlaces" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "binderPlaces") (EVar "p")))
(DTypeSig true "splitFunctionGroupErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "splitFunctionGroupErrors" ((PVar "cur") (PVar "binds")) (EBinOp "|>" (EApp (EVar "reopenedGroupErrors") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) () (ETuple (EVar "n") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstClauseLoc") (EVar "clauses"))) (EVar "cur"))))))) (EVar "binds"))) (EApp (EVar "map") (EApp (EVar "asValueDuplicate") (EApp (EVar "valueBindNames") (EVar "binds"))))))
(DTypeSig false "valueBindNames" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueBindNames" ((PVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PCons (PCon "FunClause" (PList) PWild) PWild) PWild PWild) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (EVar "binds")))
(DTypeSig false "asValueDuplicate" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "asValueDuplicate" ((PVar "values") (PCon "DuplicateBinding" (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "elem") (EVar "n")) (EVar "values")) (EApp (EApp (EVar "DuplicateValueBinding") (EVar "n")) (EVar "loc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "asValueDuplicate" (PWild (PVar "err")) (EVar "err"))
(DTypeSig false "firstClauseLoc" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstClauseLoc" ((PCons (PCon "FunClause" PWild (PVar "body")) PWild)) (EApp (EVar "firstExprLoc") (EVar "body")))
(DFunDef false "firstClauseLoc" ((PList)) (EVar "None"))
(DTypeSig false "reopenedGroupErrors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "reopenedGroupErrors" ((PVar "runs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "n") (PVar "loc")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (EApp (EApp (EVar "DuplicateBinding") (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "runs"))))
(DTypeSig true "splitMemberErrors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "splitMemberErrors" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "splitMemberErrors") (EVar "d")))
(DFunDef false "splitMemberErrors" ((PRec "DInterface" ((rf "name" None) (rf "methods" None)) true)) (EBinOp "++" (EBinOp "++" (EApp (EVar "repeatedSignatureErrors") (EVar "methods")) (EApp (EApp (EVar "unsignedDefaultErrors") (EVar "name")) (EVar "methods"))) (EApp (EVar "reopenedGroupErrors") (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" PWild) (PVar "loc")) () (EApp (EVar "Some") (ETuple (EVar "n") (EVar "loc")))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EVar "None"))))) (EVar "methods")))))
(DFunDef false "splitMemberErrors" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EVar "reopenedGroupErrors") (EApp (EApp (EVar "filterMap") (ELam ((PVar "run")) (EMatch (EVar "run") (arm (PCons (PCon "ImplMethod" (PVar "n") (PCons PWild PWild) (PVar "body")) PWild) () (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "firstExprLoc") (EVar "body"))))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "groupBy") (EVar "sameMember")) (EVar "methods")))))
(DFunDef false "splitMemberErrors" (PWild) (EListLit))
(DTypeSig false "sameMember" (TyFun (TyCon "ImplMethod") (TyFun (TyCon "ImplMethod") (TyCon "Bool"))))
(DFunDef false "sameMember" ((PCon "ImplMethod" (PVar "a") PWild PWild) (PCon "ImplMethod" (PVar "b") PWild PWild)) (EBinOp "==" (EVar "a") (EVar "b")))
(DTypeSig false "unsignedDefaultErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "unsignedDefaultErrors" ((PVar "iface") (PVar "methods")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "signedMember")) (EVar "methods"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "loc"))) (EApp (EApp (EApp (EVar "DefaultWithoutSignature") (EVar "n")) (EVar "iface")) (EVar "loc")))) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") (PCon "TyVar" (PLit (LString "_"))) (PCon "Some" PWild) (PVar "loc")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "signed")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "n") (EVar "loc"))))) (arm PWild () (EVar "None"))))) (EVar "methods")))))))
(DTypeSig false "signedMember" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "signedMember" ((PCon "IfaceMethod" PWild (PCon "TyVar" (PLit (LString "_"))) PWild PWild)) (EVar "None"))
(DFunDef false "signedMember" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DTypeSig false "repeatedSignatureErrors" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "repeatedSignatureErrors" ((PVar "methods")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PCon "IfaceMethod" PWild (PCon "TyVar" (PLit (LString "_"))) PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (clause ((PVar "seen") (PCons (PCon "IfaceMethod" (PVar "n") PWild PWild (PVar "loc")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "seen")) (arm (PCon "Some" (PVar "first")) () (EBinOp "::" (EApp (EApp (EApp (EVar "DuplicateSignature") (EVar "n")) (EVar "loc")) (EVar "first")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "loc")) (EVar "seen"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "methods"))))
(DTypeSig true "letBindDupErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "letBindDupErrors" ((PVar "cur") (PVar "n") (PVar "clauses")) (EIf (EApp (EVar "hasNullaryClause") (EVar "clauses")) (EApp (EApp (EApp (EApp (EVar "dupClauseTail") (EVar "cur")) (EVar "n")) (EVar "False")) (EVar "clauses")) (EListLit)))
(DTypeSig false "hasNullaryClause" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Bool")))
(DFunDef false "hasNullaryClause" ((PList)) (EVar "False"))
(DFunDef false "hasNullaryClause" ((PCons (PCon "FunClause" (PVar "ps") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ps")) (EApp (EVar "hasNullaryClause") (EVar "rest"))))
(DTypeSig false "dupClauseTail" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "dupClauseTail" ((PVar "cur") (PVar "n") (PVar "seen0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PCon "FunClause" PWild (PVar "body")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "whenL") (EVar "seen")) (EListLit (EApp (EApp (EVar "DuplicateValueBinding") (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "cur"))))) (EApp (EApp (EVar "go") (EVar "True")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "seen0")) (EVar "xs0"))))
(DTypeSig false "externSites" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "externSites" ((PVar "decls")) (ELetGroup ((lgb "site" (clause ((PCon "DExtern" (PVar "d"))) (EListLit (ETuple (EFieldAccess (EVar "d") "edName") (EApp (EVar "Some") (EFieldAccess (EVar "d") "edLoc"))))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "site") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "flatMap") (EVar "site")) (EVar "decls"))))
(DTypeSig true "whenL" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "whenL" ((PCon "True") (PVar "xs")) (EVar "xs"))
(DFunDef false "whenL" ((PCon "False") PWild) (EListLit))
(DTypeSig true "dvbName" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "dvbName" ((PCon "DuplicateValueBinding" (PVar "n") PWild)) (EVar "n"))
(DFunDef false "dvbName" (PWild) (ELit (LString "")))
(DTypeSig true "dupSigName" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "dupSigName" ((PCon "DuplicateSignature" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "dupSigName" (PWild) (ELit (LString "")))
(DTypeSig true "dbName" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "dbName" ((PCon "DuplicateBinding" (PVar "n") PWild)) (EVar "n"))
(DFunDef false "dbName" ((PCon "DuplicateValueBinding" (PVar "n") PWild)) (EVar "n"))
(DFunDef false "dbName" (PWild) (ELit (LString "")))
(DTypeSig true "filterOutNamesIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "ResError") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "filterOutNamesIn" ((PVar "names") (PVar "nameOf") (PVar "errs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "nameOf") (EVar "e"))) (EVar "names"))))) (EVar "errs")))
(DTypeSig true "dupSignatureErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "dupSignatureErrors" ((PVar "prog")) (EApp (EApp (EVar "dupSigGo") (EVar "prog")) (EVar "omEmpty")))
(DTypeSig false "dupSigGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "dupSigGo" ((PList) PWild) (EListLit))
(DFunDef false "dupSigGo" ((PCons (PVar "d") (PVar "rest")) (PVar "seen")) (EMatch (EApp (EVar "dupSigOf") (EVar "d")) (arm (PCon "Some" (PTuple (PVar "n") (PVar "loc"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "seen")) (arm (PCon "Some" (PVar "earlierLoc")) () (EBinOp "::" (EApp (EApp (EApp (EVar "DuplicateSignature") (EVar "n")) (EVar "loc")) (EVar "earlierLoc")) (EApp (EApp (EVar "dupSigGo") (EVar "rest")) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EVar "dupSigGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "loc")) (EVar "seen")))))) (arm (PCon "None") () (EApp (EApp (EVar "dupSigGo") (EVar "rest")) (EVar "seen")))))
(DTypeSig false "dupSigOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "dupSigOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "dupSigOf") (EVar "d")))
(DFunDef false "dupSigOf" ((PCon "DTypeSig" PWild (PVar "n") PWild (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "Some") (EVar "site")))))
(DFunDef false "dupSigOf" (PWild) (EVar "None"))
(DTypeSig true "orphanSignatureErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "orphanSignatureErrors" ((PVar "prog")) (EBlock (DoLet false false (PVar "sigs") (EApp (EApp (EVar "flatMap") (EVar "sigEntryOf")) (EVar "prog"))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "valueBinderNames")) (EVar "prog"))) (EVar "omEmpty"))) (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "sigs"))) (EVar "omEmpty"))) (DoLet false false (PVar "unsigned") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "signed"))))) (EApp (EVar "omKeys") (EVar "bound")))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "orphanSigError") (EVar "bound")) (EVar "unsigned"))) (EVar "sigs")))))
(DTypeSig false "sigEntryOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "sigEntryOf" ((PVar "d")) (EMatch (EApp (EVar "dupSigOf") (EVar "d")) (arm (PCon "Some" (PVar "entry")) () (EListLit (EVar "entry"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "valueBinderNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueBinderNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "valueBinderNames") (EVar "d")))
(DFunDef false "valueBinderNames" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true))) (EListLit (EVar "n")))
(DFunDef false "valueBinderNames" ((PVar "d")) (EApp (EVar "declBinderNames") (EVar "d")))
(DTypeSig false "orphanSigError" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "orphanSigError" ((PVar "bound") (PVar "unsigned") (PTuple (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EListLit) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EListLit (EApp (EApp (EApp (EVar "OrphanSignature") (EVar "n")) (EVar "loc")) (EVar "None"))) (EIf (EVar "otherwise") (EListLit (EApp (EApp (EApp (EVar "OrphanSignature") (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "bestOfNames") (EApp (EVar "sugQueryOf") (EVar "n"))) (EVar "unsigned")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "dupValueBindingErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "dupValueBindingErrors" ((PVar "prog")) (EApp (EApp (EApp (EVar "dupValGo") (EVar "None")) (EVar "False")) (EVar "prog")))
(DTypeSig false "dupValGo" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "dupValGo" (PWild PWild (PList)) (EListLit))
(DFunDef false "dupValGo" ((PVar "run") (PVar "sawNullary") (PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "isTransparentDecl") (EVar "d")) (EApp (EApp (EApp (EVar "dupValGo") (EVar "run")) (EVar "sawNullary")) (EVar "rest")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "dupValClause") (EVar "d")) (arm (PCon "Some" (PTuple (PVar "n") (PVar "isNull") (PVar "body"))) () (EBlock (DoLet false false (PVar "continuing") (EBinOp "==" (EVar "run") (EApp (EVar "Some") (EVar "n")))) (DoLet false false (PVar "dup") (EBinOp "&&" (EVar "continuing") (EBinOp "||" (EVar "sawNullary") (EVar "isNull")))) (DoLet false false (PVar "errs") (EIf (EVar "dup") (EListLit (EApp (EApp (EVar "DuplicateValueBinding") (EVar "n")) (EApp (EVar "firstExprLoc") (EVar "body")))) (EListLit))) (DoLet false false (PVar "sawNullary2") (EBinOp "||" (EBinOp "&&" (EVar "continuing") (EVar "sawNullary")) (EVar "isNull"))) (DoExpr (EBinOp "++" (EVar "errs") (EApp (EApp (EApp (EVar "dupValGo") (EApp (EVar "Some") (EVar "n"))) (EVar "sawNullary2")) (EVar "rest")))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "dupValGo") (EVar "None")) (EVar "False")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dupValClause" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Bool") (TyCon "Expr")))))
(DFunDef false "dupValClause" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "dupValClause") (EVar "d")))
(DFunDef false "dupValClause" ((PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "isEmptyL") (EVar "ps")) (EVar "body"))))
(DFunDef false "dupValClause" (PWild) (EVar "None"))
(DTypeSig false "valueDeclName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueDeclName" ((PVar "d")) (EMatch (EApp (EVar "dupValClause") (EVar "d")) (arm (PCon "Some" (PTuple (PVar "n") (PCon "True") PWild)) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))
(DTypeSig false "isTransparentDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isTransparentDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "isTransparentDecl") (EVar "d")))
(DFunDef false "isTransparentDecl" ((PCon "DTypeSig" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isTransparentDecl" (PWild) (EVar "False"))
(DTypeSig true "clauseArityErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "clauseArityErrors" (PWild (PList)) (EListLit))
(DFunDef false "clauseArityErrors" ((PVar "n") (PCons (PTuple (PVar "a") PWild) (PVar "rest"))) (ELetGroup ((lgb "against" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "b") (PVar "l")) (PVar "more"))) (EIf (EBinOp "==" (EVar "b") (EVar "a")) (EApp (EVar "against") (EVar "more")) (EIf (EVar "otherwise") (EListLit (EApp (EApp (EApp (EApp (EVar "ClauseArityMismatch") (EVar "n")) (EVar "a")) (EVar "b")) (EVar "l"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "against") (EVar "rest"))))
(DTypeSig true "funClauseArity" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "FunClause") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "funClauseArity" ((PVar "cur") (PCon "FunClause" (PVar "ps") (PVar "body"))) (ETuple (EApp (EVar "listLen") (EVar "ps")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "cur"))))
(DTypeSig true "topClauseArityErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "topClauseArityErrors" ((PVar "prog")) (EApp (EApp (EApp (EVar "topArityGo") (ELit (LString ""))) (EListLit)) (EVar "prog")))
(DTypeSig false "topArityGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "topArityGo" ((PVar "run") (PVar "acc") (PList)) (EApp (EApp (EVar "clauseArityErrors") (EVar "run")) (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "topArityGo" ((PVar "run") (PVar "acc") (PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "isTransparentDecl") (EVar "d")) (EApp (EApp (EApp (EVar "topArityGo") (EVar "run")) (EVar "acc")) (EVar "rest")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "topArityClauses") (EVar "d")) (arm (PList) () (EBinOp "++" (EApp (EApp (EVar "clauseArityErrors") (EVar "run")) (EApp (EVar "reverseL") (EVar "acc"))) (EApp (EApp (EApp (EVar "topArityGo") (ELit (LString ""))) (EListLit)) (EVar "rest")))) (arm (PVar "entries") () (EApp (EApp (EApp (EApp (EVar "topArityEntries") (EVar "run")) (EVar "acc")) (EVar "entries")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "topArityEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "topArityEntries" ((PVar "run") (PVar "acc") (PList) (PVar "rest")) (EApp (EApp (EApp (EVar "topArityGo") (EVar "run")) (EVar "acc")) (EVar "rest")))
(DFunDef false "topArityEntries" ((PVar "run") (PVar "acc") (PCons (PTuple (PVar "n") (PVar "entry")) (PVar "more")) (PVar "rest")) (EIf (EBinOp "==" (EVar "run") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "topArityEntries") (EVar "run")) (EBinOp "::" (EVar "entry") (EVar "acc"))) (EVar "more")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EApp (EVar "clauseArityErrors") (EVar "run")) (EApp (EVar "reverseL") (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "topArityEntries") (EVar "n")) (EListLit (EVar "entry"))) (EVar "more")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "siteOrBody" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "siteOrBody" ((PVar "site") (PVar "body")) (EIf (EBinOp "==" (EVar "site") (EVar "noDeclLoc")) (EApp (EVar "firstExprLoc") (EVar "body")) (EIf (EVar "otherwise") (EApp (EVar "Some") (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "topArityClauses" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "topArityClauses" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topArityClauses") (EVar "d")))
(DFunDef false "topArityClauses" ((PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") (PVar "site") PWild)) (EListLit (ETuple (EVar "n") (ETuple (EApp (EVar "listLen") (EVar "ps")) (EApp (EApp (EVar "siteOrBody") (EVar "site")) (EVar "body"))))))
(DFunDef false "topArityClauses" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "flatMap") (EVar "letBindArityClauses")) (EVar "binds")))
(DFunDef false "topArityClauses" (PWild) (EListLit))
(DTypeSig false "letBindArityClauses" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "letBindArityClauses" ((PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (ETuple (EVar "n") (ETuple (EApp (EVar "listLen") (EVar "ps")) (EApp (EApp (EVar "siteOrBody") (EVar "site")) (EVar "body")))))))) (EVar "clauses")))
(DTypeSig true "declClauseArityErrors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "declClauseArityErrors" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declClauseArityErrors") (EVar "d")))
(DFunDef false "declClauseArityErrors" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EVar "implArityErrors") (EVar "methods")))
(DFunDef false "declClauseArityErrors" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "ifaceDefaultArityErrors")) (EVar "methods")))
(DFunDef false "declClauseArityErrors" (PWild) (EListLit))
(DTypeSig false "implArityErrors" (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "implArityErrors" ((PVar "ms")) (EBlock (DoLet false false (PVar "arities") (EApp (EVar "implClauseArities") (EVar "ms"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "memberClauseErrors") (EVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "arities")))))) (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "implMethodName")) (EVar "ms")))))))
(DTypeSig false "implClauseArities" (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "implClauseArities" ((PVar "ms")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "ImplMethod" (PVar "m") (PVar "ps") (PVar "body"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EBinOp "::" (ETuple (EApp (EVar "listLen") (EVar "ps")) (EApp (EVar "firstExprLoc") (EVar "body"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "ms"))))
(DTypeSig false "ifaceDefaultArityErrors" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "ifaceDefaultArityErrors" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "cs"))) (PVar "mloc"))) (EApp (EApp (EVar "memberClauseErrors") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "funClauseArity") (EVar "mloc"))) (EVar "cs"))))
(DFunDef false "ifaceDefaultArityErrors" (PWild) (EListLit))
(DTypeSig false "memberClauseErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "memberClauseErrors" ((PVar "n") (PAs "clauses" (PCons (PTuple (PLit (LInt 0)) PWild) (PVar "rest")))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "DuplicateValueBinding") (EVar "n")) (EApp (EVar "snd") (EVar "c"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "fst") (EVar "c")) (ELit (LInt 0))))) (EVar "rest"))) (EApp (EApp (EVar "clauseArityErrors") (EVar "n")) (EVar "clauses"))))
(DFunDef false "memberClauseErrors" ((PVar "n") (PVar "clauses")) (EApp (EApp (EVar "clauseArityErrors") (EVar "n")) (EVar "clauses")))
(DTypeSig true "contiguityErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "contiguityErrors" ((PVar "prog")) (EApp (EApp (EApp (EVar "contigGo") (ELit (LInt 0))) (EVar "omEmpty")) (EVar "prog")))
(DTypeSig false "contigGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "contigGo" (PWild PWild (PList)) (EListLit))
(DFunDef false "contigGo" ((PVar "position") (PVar "seen") (PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "isTransparentDecl") (EVar "d")) (EApp (EApp (EApp (EVar "contigGo") (EVar "position")) (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "names") (EApp (EVar "declBinderNames") (EVar "d"))) (DoLet false true (PVar "reopened") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "seen")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "previous")) () (EBinOp "/=" (EBinOp "+" (EVar "previous") (ELit (LInt 1))) (EVar "position")))))) (DoLet false false (PVar "repeated") (EApp (EApp (EVar "filterList") (EVar "reopened")) (EVar "names"))) (DoLet false false (PVar "errs") (EMatch (EVar "repeated") (arm (PList) () (EListLit)) (arm (PVar "ns") () (EBlock (DoLet false false (PVar "loc") (EApp (EVar "declLoc") (EVar "d"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "asValueDuplicate") (EApp (EVar "valueDeclName") (EVar "d"))) (EApp (EApp (EVar "DuplicateBinding") (EVar "n")) (EVar "loc"))))) (EVar "ns"))))))) (DoLet false false (PVar "updated") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "position")) (EVar "m")))) (EVar "seen")) (EVar "names"))) (DoExpr (EBinOp "++" (EVar "errs") (EApp (EApp (EApp (EVar "contigGo") (EBinOp "+" (EVar "position") (ELit (LInt 1)))) (EVar "updated")) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "declLoc" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "declLoc" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declLoc") (EVar "d")))
(DFunDef false "declLoc" ((PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EApp (EVar "firstExprLoc") (EVar "body")))
(DFunDef false "declLoc" (PWild) (EVar "None"))
(DTypeSig true "externWithBodyErrors" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "externWithBodyErrors" ((PList) PWild) (EListLit))
(DFunDef false "externWithBodyErrors" ((PVar "externs") (PVar "prog")) (ELetGroup ((lgb "names" (clause () (EApp (EApp (EVar "omFromNames") (EVar "externs")) (EVar "omEmpty")))) (lgb "bodyError" (clause ((PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "site") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")) (EApp (EVar "Some") (EApp (EApp (EVar "ExternWithBody") (EVar "n")) (EApp (EVar "Some") (EVar "site")))) (EVar "None"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "bodyError") (EVar "d"))) (clause (PWild) (EVar "None")))) (EApp (EApp (EVar "filterMap") (EVar "bodyError")) (EVar "prog"))))
(DTypeSig true "duplicateErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "duplicateErrors" ((PVar "modId") (PVar "preludeDecls") (PVar "prog")) (EBlock (DoLet false false (PVar "seed") (EBinOp "/=" (EVar "modId") (EVar "preludeModuleId"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "namedLocs") (EVar "dataRecordNames")) (EVar "prog"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "namedLocs") (EVar "ctorNames")) (EVar "prog"))) (DoLet false false (PVar "ifaces") (EApp (EApp (EVar "namedLocs") (ELam ((PVar "ds")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "interfaceList") (EVar "ds"))))) (EVar "prog"))) (DoLet false false (PVar "preludeIfaces") (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "interfaceList") (EVar "preludeDecls"))))) (DoLet false false (PVar "effects") (EApp (EApp (EVar "namedLocs") (EVar "effectNames")) (EVar "prog"))) (DoLet false false (PVar "preludeCtors") (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EVar "ctorNames") (EVar "preludeDecls")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "built-in effect label"))) (EListLit (ELit (LString "IO")))) (EVar "effects")) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "effect"))) (EApp (EApp (EVar "unreserved") (EListLit (ELit (LString "IO")))) (EVar "effects"))) (EVar "omEmpty"))) (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "built-in type"))) (EVar "primitiveTypes")) (EVar "types"))) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "type"))) (EApp (EApp (EVar "unreserved") (EVar "primitiveTypes")) (EVar "types"))) (EVar "omEmpty"))) (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "built-in constructor"))) (EVar "primitiveConstructors")) (EVar "ctors"))) (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "prelude constructor"))) (EVar "preludeCtors")) (EVar "ctors"))) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "constructor"))) (EApp (EApp (EVar "unreserved") (EBinOp "++" (EVar "primitiveConstructors") (EVar "preludeCtors"))) (EVar "ctors"))) (EVar "omEmpty"))) (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "prelude interface"))) (EVar "preludeIfaces")) (EVar "ifaces"))) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "interface"))) (EApp (EApp (EVar "unreserved") (EVar "preludeIfaces")) (EVar "ifaces"))) (EVar "omEmpty"))) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "extern"))) (EApp (EVar "externSites") (EVar "prog"))) (EVar "omEmpty"))) (EApp (EVar "ifaceMethodCollisions") (EVar "prog"))))))
(DTypeSig false "reservedClashes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "reservedClashes" ((PVar "kind") (PVar "reserved") (PVar "named")) (EBlock (DoLet false false (PVar "reservedSet") (EApp (EApp (EVar "omFromNames") (EVar "reserved")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "n") (PVar "l"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "reservedSet")) (EListLit (EApp (EApp (EApp (EVar "DuplicateDefinition") (EVar "kind")) (EVar "n")) (EVar "l"))) (EListLit)))) (EVar "named")))))
(DTypeSig false "unreserved" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unreserved" ((PVar "reserved") (PVar "named")) (EBlock (DoLet false false (PVar "reservedSet") (EApp (EApp (EVar "omFromNames") (EVar "reserved")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "declared")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "declared"))) (EVar "reservedSet"))))) (EVar "named")))))
(DTypeSig false "ownDups" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ownDups" (PWild (PList) PWild) (EListLit))
(DFunDef false "ownDups" ((PVar "kind") (PCons (PTuple (PVar "n") (PVar "l")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (EApp (EApp (EApp (EVar "DuplicateDefinition") (EVar "kind")) (EVar "n")) (EVar "l")) (EApp (EApp (EApp (EVar "ownDups") (EVar "kind")) (EVar "rest")) (EVar "seen"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ownDups") (EVar "kind")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "namedLocs" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "namedLocs" ((PVar "names") (PVar "decls")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "declNameLoc") (EVar "d"))))) (EApp (EVar "names") (EListLit (EVar "d")))))) (EVar "decls")))
(DTypeSig false "ifaceMethodCollisions" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "ifaceMethodCollisions" ((PVar "prog")) (EApp (EApp (EVar "ifaceMethodCollisionsGo") (EVar "omEmpty")) (EApp (EVar "ownInterfaceMethodSpans") (EVar "prog"))))
(DTypeSig false "ifaceMethodCollisionsGo" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "ifaceMethodCollisionsGo" (PWild (PList)) (EListLit))
(DFunDef false "ifaceMethodCollisionsGo" ((PVar "seen") (PCons (PTuple (PVar "iname") (PVar "ms")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "ifaceMethodErrs") (EVar "iname")) (EVar "seen")) (EVar "ms")) (EApp (EApp (EVar "ifaceMethodCollisionsGo") (EApp (EApp (EApp (EVar "addIfaceMethods") (EVar "iname")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ms"))) (EVar "seen"))) (EVar "rest"))))
(DTypeSig false "ifaceMethodErrs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ifaceMethodErrs" ((PVar "iname") (PVar "seen") (PVar "ms0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "m") (PVar "loc")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "seen")) (arm (PCon "Some" (PVar "prev")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "DuplicateInterfaceMethod") (EVar "m")) (EVar "prev")) (EVar "iname")) (EVar "loc")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "ms0"))))
(DTypeSig false "addIfaceMethods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "addIfaceMethods" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "addIfaceMethods" ((PVar "iname") (PCons (PVar "m") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "seen")) (EApp (EApp (EApp (EVar "addIfaceMethods") (EVar "iname")) (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "addIfaceMethods") (EVar "iname")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EVar "iname")) (EVar "seen"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "methodValueCollisions" (TyFun (TyCon "NameScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "methodValueCollisions" ((PVar "scope") (PVar "prog")) (EMatch (EApp (EVar "scopeCollisions") (EVar "scope")) (arm (PList) () (EListLit)) (arm (PVar "collisions") () (EBlock (DoLet false false (PVar "ifaces") (EApp (EVar "ownInterfaceMethods") (EVar "prog"))) (DoLet false true (PVar "methodClash") (ELam ((PVar "c")) (EMatch (EFieldAccess (EVar "c") "ncRungs") (arm (PTuple (PCon "RungOwn") (PCon "RungOwn")) () (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "DuplicateMethodValue") (EFieldAccess (EVar "c") "ncName")) (EVar "i")) (EFieldAccess (EVar "c") "ncLoc")))) (EApp (EApp (EVar "firstDeclaringIface") (EFieldAccess (EVar "c") "ncName")) (EVar "ifaces")))) (arm PWild () (EVar "None"))))) (DoExpr (EApp (EApp (EVar "filterMap") (EVar "methodClash")) (EVar "collisions")))))))
(DTypeSig false "firstDeclaringIface" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstDeclaringIface" ((PVar "m") (PVar "ifaces")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "find") (ELam ((PVar "i")) (EApp (EApp (EVar "contains") (EVar "m")) (EApp (EVar "snd") (EVar "i"))))) (EVar "ifaces"))))
(DTypeSig false "ownInterfaceMethods" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ownInterfaceMethods" ((PVar "prog")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "ms"))) (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ms"))))) (EApp (EVar "ownInterfaceMethodSpans") (EVar "prog"))))
(DTypeSig false "ownInterfaceMethodSpans" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "ownInterfaceMethodSpans" ((PList)) (EListLit))
(DFunDef false "ownInterfaceMethodSpans" ((PCons (PRec "DInterface" ((rf "name" (PVar "n")) (rf "methods" None) (rf "ifaceNameLoc" None)) true) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "map") (EApp (EVar "methodSpan") (EVar "ifaceNameLoc"))) (EVar "methods"))) (EApp (EVar "ownInterfaceMethodSpans") (EVar "rest"))))
(DFunDef false "ownInterfaceMethodSpans" ((PCons PWild (PVar "rest"))) (EApp (EVar "ownInterfaceMethodSpans") (EVar "rest")))
(DTypeSig false "methodSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "methodSpan" ((PVar "nameLoc") (PCon "IfaceMethod" (PVar "m") PWild PWild (PVar "loc"))) (ETuple (EVar "m") (EApp (EApp (EVar "orElse") (EVar "loc")) (EVar "nameLoc"))))
(DTypeSig true "findDups" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "findDups" ((PVar "seen") (PVar "names")) (EApp (EApp (EVar "findDupsGo") (EApp (EApp (EVar "omFromNames") (EVar "seen")) (EVar "omEmpty"))) (EVar "names")))
(DTypeSig false "findDupsGo" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "findDupsGo" (PWild (PList)) (EListLit))
(DFunDef false "findDupsGo" ((PVar "seen") (PCons (PVar "n") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "findDupsGo") (EVar "seen")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "findDupsGo") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "patBindings" false) (mem "declBinderNames" false) (mem "Loc" true) (mem "declNameLoc" false) (mem "orElseLoc" false) (mem "writtenLoc" false) (mem "Ty" true) (mem "Pat" true) (mem "RecPatField" true) (mem "implMethodName" false) (mem "noDeclLoc" false) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Decl" true) (mem "ExternDecl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "firstExprLoc" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "reverseL" false) (mem "filterList" false) (mem "dedup" false) (mem "dedupBy" false) (mem "isEmptyL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "dataRecordNames" false) (mem "effectNames" false) (mem "ctorNames" false) (mem "interfaceList" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameRung" true) (mem "NameScope" false) (mem "scopeCollisions" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "primitiveTypes" false) (mem "primitiveConstructors" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "sugQueryOf" false) (mem "bestOfNames" false))))
(DTypeSig true "patsBindings" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patsBindings" ((PVar "ps")) (EApp (EApp (EDictApp "flatMap") (EVar "patBindings")) (EVar "ps")))
(DTypeSig true "patGroupDupErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "patGroupDupErrors" ((PVar "loc") (PVar "kind") (PVar "ps")) (EMatch (EApp (EApp (EVar "findDups") (EListLit)) (EApp (EVar "patsBindings") (EVar "ps"))) (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "at"))) (EApp (EApp (EApp (EVar "DuplicateBinder") (EVar "kind")) (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EVar "loc"))))) (EApp (EApp (EVar "repeatedBinders") (EVar "omEmpty")) (EApp (EApp (EDictApp "flatMap") (EVar "binderPlaces")) (EVar "ps")))))))
(DTypeSig false "repeatedBinders" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "repeatedBinders" (PWild (PList)) (EListLit))
(DFunDef false "repeatedBinders" ((PVar "seen") (PCons (PTuple (PVar "n") (PVar "at")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (ETuple (EVar "n") (EVar "at")) (EApp (EApp (EVar "repeatedBinders") (EVar "seen")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "repeatedBinders") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "binderPlaces" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "binderPlaces" ((PCon "PVar" (PVar "x") (PVar "loc") PWild)) (EListLit (ETuple (EVar "x") (EApp (EVar "writtenLoc") (EVar "loc")))))
(DFunDef false "binderPlaces" ((PCon "PAs" (PVar "x") (PVar "loc") PWild (PVar "p"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EVar "writtenLoc") (EVar "loc"))) (EApp (EVar "binderPlaces") (EVar "p"))))
(DFunDef false "binderPlaces" ((POr (PCon "PCon" PWild PWild (PVar "ps")) (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")))) (EApp (EApp (EDictApp "flatMap") (EVar "binderPlaces")) (EVar "ps")))
(DFunDef false "binderPlaces" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "++" (EApp (EVar "binderPlaces") (EVar "h")) (EApp (EVar "binderPlaces") (EVar "t"))))
(DFunDef false "binderPlaces" ((POr (PCon "POr" (PCons (PVar "p") PWild)) (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "binderPlaces") (EVar "p")))
(DFunDef false "binderPlaces" ((PCon "PRec" PWild PWild (PVar "fields") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "fieldBinderPlaces")) (EVar "fields")))
(DFunDef false "binderPlaces" ((POr (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "POr" (PList)))) (EListLit))
(DTypeSig false "fieldBinderPlaces" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "fieldBinderPlaces" ((PCon "RecPatField" (PVar "n") (PVar "l") PWild (PCon "None"))) (EListLit (ETuple (EVar "n") (EApp (EVar "writtenLoc") (EVar "l")))))
(DFunDef false "fieldBinderPlaces" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "binderPlaces") (EVar "p")))
(DTypeSig true "splitFunctionGroupErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "splitFunctionGroupErrors" ((PVar "cur") (PVar "binds")) (EBinOp "|>" (EApp (EVar "reopenedGroupErrors") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) () (ETuple (EVar "n") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstClauseLoc") (EVar "clauses"))) (EVar "cur"))))))) (EVar "binds"))) (EApp (EMethodRef "map") (EApp (EVar "asValueDuplicate") (EApp (EVar "valueBindNames") (EVar "binds"))))))
(DTypeSig false "valueBindNames" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueBindNames" ((PVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "LetBind" (PVar "n") (PCons (PCon "FunClause" (PList) PWild) PWild) PWild PWild) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (EVar "binds")))
(DTypeSig false "asValueDuplicate" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "asValueDuplicate" ((PVar "values") (PCon "DuplicateBinding" (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "values")) (EApp (EApp (EVar "DuplicateValueBinding") (EVar "n")) (EVar "loc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "asValueDuplicate" (PWild (PVar "err")) (EVar "err"))
(DTypeSig false "firstClauseLoc" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstClauseLoc" ((PCons (PCon "FunClause" PWild (PVar "body")) PWild)) (EApp (EVar "firstExprLoc") (EVar "body")))
(DFunDef false "firstClauseLoc" ((PList)) (EVar "None"))
(DTypeSig false "reopenedGroupErrors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "reopenedGroupErrors" ((PVar "runs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "n") (PVar "loc")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (EApp (EApp (EVar "DuplicateBinding") (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "runs"))))
(DTypeSig true "splitMemberErrors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "splitMemberErrors" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "splitMemberErrors") (EVar "d")))
(DFunDef false "splitMemberErrors" ((PRec "DInterface" ((rf "name" None) (rf "methods" None)) true)) (EBinOp "++" (EBinOp "++" (EApp (EVar "repeatedSignatureErrors") (EVar "methods")) (EApp (EApp (EVar "unsignedDefaultErrors") (EVar "name")) (EVar "methods"))) (EApp (EVar "reopenedGroupErrors") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" PWild) (PVar "loc")) () (EApp (EVar "Some") (ETuple (EVar "n") (EVar "loc")))) (arm (PCon "IfaceMethod" PWild PWild (PCon "None") PWild) () (EVar "None"))))) (EVar "methods")))))
(DFunDef false "splitMemberErrors" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EVar "reopenedGroupErrors") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "run")) (EMatch (EVar "run") (arm (PCons (PCon "ImplMethod" (PVar "n") (PCons PWild PWild) (PVar "body")) PWild) () (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "firstExprLoc") (EVar "body"))))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "groupBy") (EVar "sameMember")) (EVar "methods")))))
(DFunDef false "splitMemberErrors" (PWild) (EListLit))
(DTypeSig false "sameMember" (TyFun (TyCon "ImplMethod") (TyFun (TyCon "ImplMethod") (TyCon "Bool"))))
(DFunDef false "sameMember" ((PCon "ImplMethod" (PVar "a") PWild PWild) (PCon "ImplMethod" (PVar "b") PWild PWild)) (EBinOp "==" (EVar "a") (EVar "b")))
(DTypeSig false "unsignedDefaultErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "unsignedDefaultErrors" ((PVar "iface") (PVar "methods")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "signedMember")) (EVar "methods"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "loc"))) (EApp (EApp (EApp (EVar "DefaultWithoutSignature") (EVar "n")) (EVar "iface")) (EVar "loc")))) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") (PCon "TyVar" (PLit (LString "_"))) (PCon "Some" PWild) (PVar "loc")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "signed")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "n") (EVar "loc"))))) (arm PWild () (EVar "None"))))) (EVar "methods")))))))
(DTypeSig false "signedMember" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "signedMember" ((PCon "IfaceMethod" PWild (PCon "TyVar" (PLit (LString "_"))) PWild PWild)) (EVar "None"))
(DFunDef false "signedMember" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EApp (EVar "Some") (EVar "n")))
(DTypeSig false "repeatedSignatureErrors" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "repeatedSignatureErrors" ((PVar "methods")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PCon "IfaceMethod" PWild (PCon "TyVar" (PLit (LString "_"))) PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (clause ((PVar "seen") (PCons (PCon "IfaceMethod" (PVar "n") PWild PWild (PVar "loc")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "seen")) (arm (PCon "Some" (PVar "first")) () (EBinOp "::" (EApp (EApp (EApp (EVar "DuplicateSignature") (EVar "n")) (EVar "loc")) (EVar "first")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "loc")) (EVar "seen"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "methods"))))
(DTypeSig true "letBindDupErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "letBindDupErrors" ((PVar "cur") (PVar "n") (PVar "clauses")) (EIf (EApp (EVar "hasNullaryClause") (EVar "clauses")) (EApp (EApp (EApp (EApp (EVar "dupClauseTail") (EVar "cur")) (EVar "n")) (EVar "False")) (EVar "clauses")) (EListLit)))
(DTypeSig false "hasNullaryClause" (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyCon "Bool")))
(DFunDef false "hasNullaryClause" ((PList)) (EVar "False"))
(DFunDef false "hasNullaryClause" ((PCons (PCon "FunClause" (PVar "ps") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "ps")) (EApp (EVar "hasNullaryClause") (EVar "rest"))))
(DTypeSig false "dupClauseTail" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "dupClauseTail" ((PVar "cur") (PVar "n") (PVar "seen0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PCon "FunClause" PWild (PVar "body")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "whenL") (EVar "seen")) (EListLit (EApp (EApp (EVar "DuplicateValueBinding") (EVar "n")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "cur"))))) (EApp (EApp (EVar "go") (EVar "True")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "seen0")) (EVar "xs0"))))
(DTypeSig false "externSites" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "externSites" ((PVar "decls")) (ELetGroup ((lgb "site" (clause ((PCon "DExtern" (PVar "d"))) (EListLit (ETuple (EFieldAccess (EVar "d") "edName") (EApp (EVar "Some") (EFieldAccess (EVar "d") "edLoc"))))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "site") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EApp (EDictApp "flatMap") (EVar "site")) (EVar "decls"))))
(DTypeSig true "whenL" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "whenL" ((PCon "True") (PVar "xs")) (EVar "xs"))
(DFunDef false "whenL" ((PCon "False") PWild) (EListLit))
(DTypeSig true "dvbName" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "dvbName" ((PCon "DuplicateValueBinding" (PVar "n") PWild)) (EVar "n"))
(DFunDef false "dvbName" (PWild) (ELit (LString "")))
(DTypeSig true "dupSigName" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "dupSigName" ((PCon "DuplicateSignature" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "dupSigName" (PWild) (ELit (LString "")))
(DTypeSig true "dbName" (TyFun (TyCon "ResError") (TyCon "String")))
(DFunDef false "dbName" ((PCon "DuplicateBinding" (PVar "n") PWild)) (EVar "n"))
(DFunDef false "dbName" ((PCon "DuplicateValueBinding" (PVar "n") PWild)) (EVar "n"))
(DFunDef false "dbName" (PWild) (ELit (LString "")))
(DTypeSig true "filterOutNamesIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "ResError") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "filterOutNamesIn" ((PVar "names") (PVar "nameOf") (PVar "errs")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "nameOf") (EVar "e"))) (EVar "names"))))) (EVar "errs")))
(DTypeSig true "dupSignatureErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "dupSignatureErrors" ((PVar "prog")) (EApp (EApp (EVar "dupSigGo") (EVar "prog")) (EVar "omEmpty")))
(DTypeSig false "dupSigGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "dupSigGo" ((PList) PWild) (EListLit))
(DFunDef false "dupSigGo" ((PCons (PVar "d") (PVar "rest")) (PVar "seen")) (EMatch (EApp (EVar "dupSigOf") (EVar "d")) (arm (PCon "Some" (PTuple (PVar "n") (PVar "loc"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "seen")) (arm (PCon "Some" (PVar "earlierLoc")) () (EBinOp "::" (EApp (EApp (EApp (EVar "DuplicateSignature") (EVar "n")) (EVar "loc")) (EVar "earlierLoc")) (EApp (EApp (EVar "dupSigGo") (EVar "rest")) (EVar "seen")))) (arm (PCon "None") () (EApp (EApp (EVar "dupSigGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "loc")) (EVar "seen")))))) (arm (PCon "None") () (EApp (EApp (EVar "dupSigGo") (EVar "rest")) (EVar "seen")))))
(DTypeSig false "dupSigOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "dupSigOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "dupSigOf") (EVar "d")))
(DFunDef false "dupSigOf" ((PCon "DTypeSig" PWild (PVar "n") PWild (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "Some") (EVar "site")))))
(DFunDef false "dupSigOf" (PWild) (EVar "None"))
(DTypeSig true "orphanSignatureErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "orphanSignatureErrors" ((PVar "prog")) (EBlock (DoLet false false (PVar "sigs") (EApp (EApp (EDictApp "flatMap") (EVar "sigEntryOf")) (EVar "prog"))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "valueBinderNames")) (EVar "prog"))) (EVar "omEmpty"))) (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "sigs"))) (EVar "omEmpty"))) (DoLet false false (PVar "unsigned") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "signed"))))) (EApp (EVar "omKeys") (EVar "bound")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "orphanSigError") (EVar "bound")) (EVar "unsigned"))) (EVar "sigs")))))
(DTypeSig false "sigEntryOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "sigEntryOf" ((PVar "d")) (EMatch (EApp (EVar "dupSigOf") (EVar "d")) (arm (PCon "Some" (PVar "entry")) () (EListLit (EVar "entry"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "valueBinderNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueBinderNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "valueBinderNames") (EVar "d")))
(DFunDef false "valueBinderNames" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true))) (EListLit (EVar "n")))
(DFunDef false "valueBinderNames" ((PVar "d")) (EApp (EVar "declBinderNames") (EVar "d")))
(DTypeSig false "orphanSigError" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "orphanSigError" ((PVar "bound") (PVar "unsigned") (PTuple (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EListLit) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "n")) (ELit (LInt 3))) (EListLit (EApp (EApp (EApp (EVar "OrphanSignature") (EVar "n")) (EVar "loc")) (EVar "None"))) (EIf (EVar "otherwise") (EListLit (EApp (EApp (EApp (EVar "OrphanSignature") (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "bestOfNames") (EApp (EVar "sugQueryOf") (EVar "n"))) (EVar "unsigned")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "dupValueBindingErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "dupValueBindingErrors" ((PVar "prog")) (EApp (EApp (EApp (EVar "dupValGo") (EVar "None")) (EVar "False")) (EVar "prog")))
(DTypeSig false "dupValGo" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "dupValGo" (PWild PWild (PList)) (EListLit))
(DFunDef false "dupValGo" ((PVar "run") (PVar "sawNullary") (PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "isTransparentDecl") (EVar "d")) (EApp (EApp (EApp (EVar "dupValGo") (EVar "run")) (EVar "sawNullary")) (EVar "rest")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "dupValClause") (EVar "d")) (arm (PCon "Some" (PTuple (PVar "n") (PVar "isNull") (PVar "body"))) () (EBlock (DoLet false false (PVar "continuing") (EBinOp "==" (EVar "run") (EApp (EVar "Some") (EVar "n")))) (DoLet false false (PVar "dup") (EBinOp "&&" (EVar "continuing") (EBinOp "||" (EVar "sawNullary") (EVar "isNull")))) (DoLet false false (PVar "errs") (EIf (EVar "dup") (EListLit (EApp (EApp (EVar "DuplicateValueBinding") (EVar "n")) (EApp (EVar "firstExprLoc") (EVar "body")))) (EListLit))) (DoLet false false (PVar "sawNullary2") (EBinOp "||" (EBinOp "&&" (EVar "continuing") (EVar "sawNullary")) (EVar "isNull"))) (DoExpr (EBinOp "++" (EVar "errs") (EApp (EApp (EApp (EVar "dupValGo") (EApp (EVar "Some") (EVar "n"))) (EVar "sawNullary2")) (EVar "rest")))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "dupValGo") (EVar "None")) (EVar "False")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dupValClause" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Bool") (TyCon "Expr")))))
(DFunDef false "dupValClause" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "dupValClause") (EVar "d")))
(DFunDef false "dupValClause" ((PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "isEmptyL") (EVar "ps")) (EVar "body"))))
(DFunDef false "dupValClause" (PWild) (EVar "None"))
(DTypeSig false "valueDeclName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "valueDeclName" ((PVar "d")) (EMatch (EApp (EVar "dupValClause") (EVar "d")) (arm (PCon "Some" (PTuple (PVar "n") (PCon "True") PWild)) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))
(DTypeSig false "isTransparentDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isTransparentDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "isTransparentDecl") (EVar "d")))
(DFunDef false "isTransparentDecl" ((PCon "DTypeSig" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isTransparentDecl" (PWild) (EVar "False"))
(DTypeSig true "clauseArityErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "clauseArityErrors" (PWild (PList)) (EListLit))
(DFunDef false "clauseArityErrors" ((PVar "n") (PCons (PTuple (PVar "a") PWild) (PVar "rest"))) (ELetGroup ((lgb "against" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "b") (PVar "l")) (PVar "more"))) (EIf (EBinOp "==" (EVar "b") (EVar "a")) (EApp (EVar "against") (EVar "more")) (EIf (EVar "otherwise") (EListLit (EApp (EApp (EApp (EApp (EVar "ClauseArityMismatch") (EVar "n")) (EVar "a")) (EVar "b")) (EVar "l"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "against") (EVar "rest"))))
(DTypeSig true "funClauseArity" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "FunClause") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "funClauseArity" ((PVar "cur") (PCon "FunClause" (PVar "ps") (PVar "body"))) (ETuple (EApp (EVar "listLen") (EVar "ps")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstExprLoc") (EVar "body"))) (EVar "cur"))))
(DTypeSig true "topClauseArityErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "topClauseArityErrors" ((PVar "prog")) (EApp (EApp (EApp (EVar "topArityGo") (ELit (LString ""))) (EListLit)) (EVar "prog")))
(DTypeSig false "topArityGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "topArityGo" ((PVar "run") (PVar "acc") (PList)) (EApp (EApp (EVar "clauseArityErrors") (EVar "run")) (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "topArityGo" ((PVar "run") (PVar "acc") (PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "isTransparentDecl") (EVar "d")) (EApp (EApp (EApp (EVar "topArityGo") (EVar "run")) (EVar "acc")) (EVar "rest")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "topArityClauses") (EVar "d")) (arm (PList) () (EBinOp "++" (EApp (EApp (EVar "clauseArityErrors") (EVar "run")) (EApp (EVar "reverseL") (EVar "acc"))) (EApp (EApp (EApp (EVar "topArityGo") (ELit (LString ""))) (EListLit)) (EVar "rest")))) (arm (PVar "entries") () (EApp (EApp (EApp (EApp (EVar "topArityEntries") (EVar "run")) (EVar "acc")) (EVar "entries")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "topArityEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "topArityEntries" ((PVar "run") (PVar "acc") (PList) (PVar "rest")) (EApp (EApp (EApp (EVar "topArityGo") (EVar "run")) (EVar "acc")) (EVar "rest")))
(DFunDef false "topArityEntries" ((PVar "run") (PVar "acc") (PCons (PTuple (PVar "n") (PVar "entry")) (PVar "more")) (PVar "rest")) (EIf (EBinOp "==" (EVar "run") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "topArityEntries") (EVar "run")) (EBinOp "::" (EVar "entry") (EVar "acc"))) (EVar "more")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EApp (EVar "clauseArityErrors") (EVar "run")) (EApp (EVar "reverseL") (EVar "acc"))) (EApp (EApp (EApp (EApp (EVar "topArityEntries") (EVar "n")) (EListLit (EVar "entry"))) (EVar "more")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "siteOrBody" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "siteOrBody" ((PVar "site") (PVar "body")) (EIf (EBinOp "==" (EVar "site") (EVar "noDeclLoc")) (EApp (EVar "firstExprLoc") (EVar "body")) (EIf (EVar "otherwise") (EApp (EVar "Some") (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "topArityClauses" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "topArityClauses" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topArityClauses") (EVar "d")))
(DFunDef false "topArityClauses" ((PCon "DFunDef" PWild (PVar "n") (PVar "ps") (PVar "body") (PVar "site") PWild)) (EListLit (ETuple (EVar "n") (ETuple (EApp (EVar "listLen") (EVar "ps")) (EApp (EApp (EVar "siteOrBody") (EVar "site")) (EVar "body"))))))
(DFunDef false "topArityClauses" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "flatMap") (EVar "letBindArityClauses")) (EVar "binds")))
(DFunDef false "topArityClauses" (PWild) (EListLit))
(DTypeSig false "letBindArityClauses" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "letBindArityClauses" ((PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (ETuple (EVar "n") (ETuple (EApp (EVar "listLen") (EVar "ps")) (EApp (EApp (EVar "siteOrBody") (EVar "site")) (EVar "body")))))))) (EVar "clauses")))
(DTypeSig true "declClauseArityErrors" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "declClauseArityErrors" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declClauseArityErrors") (EVar "d")))
(DFunDef false "declClauseArityErrors" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EVar "implArityErrors") (EVar "methods")))
(DFunDef false "declClauseArityErrors" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceDefaultArityErrors")) (EVar "methods")))
(DFunDef false "declClauseArityErrors" (PWild) (EListLit))
(DTypeSig false "implArityErrors" (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "implArityErrors" ((PVar "ms")) (EBlock (DoLet false false (PVar "arities") (EApp (EVar "implClauseArities") (EVar "ms"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "memberClauseErrors") (EVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "arities")))))) (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "implMethodName")) (EVar "ms")))))))
(DTypeSig false "implClauseArities" (TyFun (TyApp (TyCon "List") (TyCon "ImplMethod")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "implClauseArities" ((PVar "ms")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "ImplMethod" (PVar "m") (PVar "ps") (PVar "body"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EBinOp "::" (ETuple (EApp (EVar "listLen") (EVar "ps")) (EApp (EVar "firstExprLoc") (EVar "body"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "ms"))))
(DTypeSig false "ifaceDefaultArityErrors" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "ifaceDefaultArityErrors" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "cs"))) (PVar "mloc"))) (EApp (EApp (EVar "memberClauseErrors") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "funClauseArity") (EVar "mloc"))) (EVar "cs"))))
(DFunDef false "ifaceDefaultArityErrors" (PWild) (EListLit))
(DTypeSig false "memberClauseErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "memberClauseErrors" ((PVar "n") (PAs "clauses" (PCons (PTuple (PLit (LInt 0)) PWild) (PVar "rest")))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "DuplicateValueBinding") (EVar "n")) (EApp (EVar "snd") (EVar "c"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "fst") (EVar "c")) (ELit (LInt 0))))) (EVar "rest"))) (EApp (EApp (EVar "clauseArityErrors") (EVar "n")) (EVar "clauses"))))
(DFunDef false "memberClauseErrors" ((PVar "n") (PVar "clauses")) (EApp (EApp (EVar "clauseArityErrors") (EVar "n")) (EVar "clauses")))
(DTypeSig true "contiguityErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "contiguityErrors" ((PVar "prog")) (EApp (EApp (EApp (EVar "contigGo") (ELit (LInt 0))) (EVar "omEmpty")) (EVar "prog")))
(DTypeSig false "contigGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "contigGo" (PWild PWild (PList)) (EListLit))
(DFunDef false "contigGo" ((PVar "position") (PVar "seen") (PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "isTransparentDecl") (EVar "d")) (EApp (EApp (EApp (EVar "contigGo") (EVar "position")) (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "names") (EApp (EVar "declBinderNames") (EVar "d"))) (DoLet false true (PVar "reopened") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "seen")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "previous")) () (EBinOp "/=" (EBinOp "+" (EVar "previous") (ELit (LInt 1))) (EVar "position")))))) (DoLet false false (PVar "repeated") (EApp (EApp (EVar "filterList") (EVar "reopened")) (EVar "names"))) (DoLet false false (PVar "errs") (EMatch (EVar "repeated") (arm (PList) () (EListLit)) (arm (PVar "ns") () (EBlock (DoLet false false (PVar "loc") (EApp (EVar "declLoc") (EVar "d"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "asValueDuplicate") (EApp (EVar "valueDeclName") (EVar "d"))) (EApp (EApp (EVar "DuplicateBinding") (EVar "n")) (EVar "loc"))))) (EVar "ns"))))))) (DoLet false false (PVar "updated") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "position")) (EVar "m")))) (EVar "seen")) (EVar "names"))) (DoExpr (EBinOp "++" (EVar "errs") (EApp (EApp (EApp (EVar "contigGo") (EBinOp "+" (EVar "position") (ELit (LInt 1)))) (EVar "updated")) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "declLoc" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "declLoc" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declLoc") (EVar "d")))
(DFunDef false "declLoc" ((PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EApp (EVar "firstExprLoc") (EVar "body")))
(DFunDef false "declLoc" (PWild) (EVar "None"))
(DTypeSig true "externWithBodyErrors" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "externWithBodyErrors" ((PList) PWild) (EListLit))
(DFunDef false "externWithBodyErrors" ((PVar "externs") (PVar "prog")) (ELetGroup ((lgb "names" (clause () (EApp (EApp (EVar "omFromNames") (EVar "externs")) (EVar "omEmpty")))) (lgb "bodyError" (clause ((PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "site") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")) (EApp (EVar "Some") (EApp (EApp (EVar "ExternWithBody") (EVar "n")) (EApp (EVar "Some") (EVar "site")))) (EVar "None"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "bodyError") (EVar "d"))) (clause (PWild) (EVar "None")))) (EApp (EApp (EMethodRef "filterMap") (EVar "bodyError")) (EVar "prog"))))
(DTypeSig true "duplicateErrors" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "duplicateErrors" ((PVar "modId") (PVar "preludeDecls") (PVar "prog")) (EBlock (DoLet false false (PVar "seed") (EBinOp "/=" (EVar "modId") (EVar "preludeModuleId"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "namedLocs") (EVar "dataRecordNames")) (EVar "prog"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "namedLocs") (EVar "ctorNames")) (EVar "prog"))) (DoLet false false (PVar "ifaces") (EApp (EApp (EVar "namedLocs") (ELam ((PVar "ds")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "interfaceList") (EVar "ds"))))) (EVar "prog"))) (DoLet false false (PVar "preludeIfaces") (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "interfaceList") (EVar "preludeDecls"))))) (DoLet false false (PVar "effects") (EApp (EApp (EVar "namedLocs") (EVar "effectNames")) (EVar "prog"))) (DoLet false false (PVar "preludeCtors") (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EVar "ctorNames") (EVar "preludeDecls")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "built-in effect label"))) (EListLit (ELit (LString "IO")))) (EVar "effects")) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "effect"))) (EApp (EApp (EVar "unreserved") (EListLit (ELit (LString "IO")))) (EVar "effects"))) (EVar "omEmpty"))) (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "built-in type"))) (EVar "primitiveTypes")) (EVar "types"))) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "type"))) (EApp (EApp (EVar "unreserved") (EVar "primitiveTypes")) (EVar "types"))) (EVar "omEmpty"))) (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "built-in constructor"))) (EVar "primitiveConstructors")) (EVar "ctors"))) (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "prelude constructor"))) (EVar "preludeCtors")) (EVar "ctors"))) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "constructor"))) (EApp (EApp (EVar "unreserved") (EBinOp "++" (EVar "primitiveConstructors") (EVar "preludeCtors"))) (EVar "ctors"))) (EVar "omEmpty"))) (EApp (EApp (EApp (EVar "reservedClashes") (ELit (LString "prelude interface"))) (EVar "preludeIfaces")) (EVar "ifaces"))) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "interface"))) (EApp (EApp (EVar "unreserved") (EVar "preludeIfaces")) (EVar "ifaces"))) (EVar "omEmpty"))) (EApp (EApp (EApp (EVar "ownDups") (ELit (LString "extern"))) (EApp (EVar "externSites") (EVar "prog"))) (EVar "omEmpty"))) (EApp (EVar "ifaceMethodCollisions") (EVar "prog"))))))
(DTypeSig false "reservedClashes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "reservedClashes" ((PVar "kind") (PVar "reserved") (PVar "named")) (EBlock (DoLet false false (PVar "reservedSet") (EApp (EApp (EVar "omFromNames") (EVar "reserved")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "n") (PVar "l"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "reservedSet")) (EListLit (EApp (EApp (EApp (EVar "DuplicateDefinition") (EVar "kind")) (EVar "n")) (EVar "l"))) (EListLit)))) (EVar "named")))))
(DTypeSig false "unreserved" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unreserved" ((PVar "reserved") (PVar "named")) (EBlock (DoLet false false (PVar "reservedSet") (EApp (EApp (EVar "omFromNames") (EVar "reserved")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "declared")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "declared"))) (EVar "reservedSet"))))) (EVar "named")))))
(DTypeSig false "ownDups" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ownDups" (PWild (PList) PWild) (EListLit))
(DFunDef false "ownDups" ((PVar "kind") (PCons (PTuple (PVar "n") (PVar "l")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (EApp (EApp (EApp (EVar "DuplicateDefinition") (EVar "kind")) (EVar "n")) (EVar "l")) (EApp (EApp (EApp (EVar "ownDups") (EVar "kind")) (EVar "rest")) (EVar "seen"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ownDups") (EVar "kind")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "namedLocs" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "namedLocs" ((PVar "names") (PVar "decls")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "declNameLoc") (EVar "d"))))) (EApp (EVar "names") (EListLit (EVar "d")))))) (EVar "decls")))
(DTypeSig false "ifaceMethodCollisions" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "ifaceMethodCollisions" ((PVar "prog")) (EApp (EApp (EVar "ifaceMethodCollisionsGo") (EVar "omEmpty")) (EApp (EVar "ownInterfaceMethodSpans") (EVar "prog"))))
(DTypeSig false "ifaceMethodCollisionsGo" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "ifaceMethodCollisionsGo" (PWild (PList)) (EListLit))
(DFunDef false "ifaceMethodCollisionsGo" ((PVar "seen") (PCons (PTuple (PVar "iname") (PVar "ms")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "ifaceMethodErrs") (EVar "iname")) (EVar "seen")) (EVar "ms")) (EApp (EApp (EVar "ifaceMethodCollisionsGo") (EApp (EApp (EApp (EVar "addIfaceMethods") (EVar "iname")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ms"))) (EVar "seen"))) (EVar "rest"))))
(DTypeSig false "ifaceMethodErrs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ifaceMethodErrs" ((PVar "iname") (PVar "seen") (PVar "ms0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "m") (PVar "loc")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "seen")) (arm (PCon "Some" (PVar "prev")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "DuplicateInterfaceMethod") (EVar "m")) (EVar "prev")) (EVar "iname")) (EVar "loc")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "ms0"))))
(DTypeSig false "addIfaceMethods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "addIfaceMethods" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "addIfaceMethods" ((PVar "iname") (PCons (PVar "m") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "seen")) (EApp (EApp (EApp (EVar "addIfaceMethods") (EVar "iname")) (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "addIfaceMethods") (EVar "iname")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EVar "iname")) (EVar "seen"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "methodValueCollisions" (TyFun (TyCon "NameScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "methodValueCollisions" ((PVar "scope") (PVar "prog")) (EMatch (EApp (EVar "scopeCollisions") (EVar "scope")) (arm (PList) () (EListLit)) (arm (PVar "collisions") () (EBlock (DoLet false false (PVar "ifaces") (EApp (EVar "ownInterfaceMethods") (EVar "prog"))) (DoLet false true (PVar "methodClash") (ELam ((PVar "c")) (EMatch (EFieldAccess (EVar "c") "ncRungs") (arm (PTuple (PCon "RungOwn") (PCon "RungOwn")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "DuplicateMethodValue") (EFieldAccess (EVar "c") "ncName")) (EVar "i")) (EFieldAccess (EVar "c") "ncLoc")))) (EApp (EApp (EVar "firstDeclaringIface") (EFieldAccess (EVar "c") "ncName")) (EVar "ifaces")))) (arm PWild () (EVar "None"))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EVar "methodClash")) (EVar "collisions")))))))
(DTypeSig false "firstDeclaringIface" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "firstDeclaringIface" ((PVar "m") (PVar "ifaces")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EDictApp "find") (ELam ((PVar "i")) (EApp (EApp (EVar "contains") (EVar "m")) (EApp (EVar "snd") (EVar "i"))))) (EVar "ifaces"))))
(DTypeSig false "ownInterfaceMethods" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ownInterfaceMethods" ((PVar "prog")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "ms"))) (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ms"))))) (EApp (EVar "ownInterfaceMethodSpans") (EVar "prog"))))
(DTypeSig false "ownInterfaceMethodSpans" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "ownInterfaceMethodSpans" ((PList)) (EListLit))
(DFunDef false "ownInterfaceMethodSpans" ((PCons (PRec "DInterface" ((rf "name" (PVar "n")) (rf "methods" None) (rf "ifaceNameLoc" None)) true) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EApp (EVar "methodSpan") (EVar "ifaceNameLoc"))) (EVar "methods"))) (EApp (EVar "ownInterfaceMethodSpans") (EVar "rest"))))
(DFunDef false "ownInterfaceMethodSpans" ((PCons PWild (PVar "rest"))) (EApp (EVar "ownInterfaceMethodSpans") (EVar "rest")))
(DTypeSig false "methodSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "methodSpan" ((PVar "nameLoc") (PCon "IfaceMethod" (PVar "m") PWild PWild (PVar "loc"))) (ETuple (EVar "m") (EApp (EApp (EMethodRef "orElse") (EVar "loc")) (EVar "nameLoc"))))
(DTypeSig true "findDups" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "findDups" ((PVar "seen") (PVar "names")) (EApp (EApp (EVar "findDupsGo") (EApp (EApp (EVar "omFromNames") (EVar "seen")) (EVar "omEmpty"))) (EVar "names")))
(DTypeSig false "findDupsGo" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "findDupsGo" (PWild (PList)) (EListLit))
(DFunDef false "findDupsGo" ((PVar "seen") (PCons (PVar "n") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "findDupsGo") (EVar "seen")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "findDupsGo") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
