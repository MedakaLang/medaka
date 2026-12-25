# META
source_lines=1023
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{
  Addr(..), BinderId(..), Loc(..), Pat(..), Route(..), noBinderId, noDeclLoc
}
import ir.core_ir.{
  BinderSite(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CImplEntry,
  CProgram(..),
  CStmt(..),
  CTBranch(..),
  CTree(..),
  CallSite(..),
  DeclFacts(..),
  FailSite(..),
  LinkedRows(..),
  LinkedTables(..),
  MethodEvidence(..),
  unitTag,
  entryArityKey,
  entryKey,
  entryParts,
  entryMethod,
  implOwner,
  givenNames,
  instanceWord,
  leadingDictParams,
  linkedBody,
  linkedEntryBody,
  mapProgramBinders,
}
import ir.core_ir_sexp.{cexprSexp, faithfulSexpMode}
import ir.core_opt_inline.{abortingExterns, entryClause, isSited}
import ir.occurrence_work.{OccurrenceWork, occurrenceWork, occurrenceRuns}
import ir.core_walk.{
  bindName,
  bindPats,
  foldExpr,
  freeNames,
  nodeCount,
  patBinders,
  renameBinders,
  rewriteExprScoped,
  rewriteProgramScoped,
}
import list.{get, indexed, partition, removeAt, reverse, take}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
}
import support.content_digest.{sha256Hex}
import support.util.{dedup, joinWith, lenKey, startsWith}
import types.symbol_origins.{SymbolOrigin(..), moduleOwner}
-- Core IR specialization of a recursive function on a function argument that
-- every recursive call passes on unchanged, as GHC's static-argument
-- transformation and OCaml's flambda specialise a loop to the closure a call
-- gives it.  A call that passes such a parameter a known function, either a
-- lambda, a top-level function, a method whose definition is a function, or a
-- top-level function partially applied to variables and literals, calls a copy of
-- the function made for that value. The copy reads the value's free locals
-- through parameters of its own, appended after the original ones, and each
-- application of the parameter in its body becomes an application of the value
-- itself, which the simplifier reduces (R6) once the copy is in the program.  A
-- recursive call in the copy calls the copy.
--
-- The functions are top-level bindings and the rows of an impl method at one
-- instance, the entries a method occurrence with constant `RKey` evidence and no
-- dictionaries reaches.  A function qualifies at a parameter when every clause
-- binds that parameter by a variable or a wildcard, the variable is read only as
-- the head of an application or as the same parameter of a recursive call, every
-- reference to the function itself is such a saturated call, and a clause with
-- the wildcard does not recurse.  Rows that take leading dictionary parameters,
-- and functions an `@noinline` attribute marks, are left alone.
--
-- The value is evaluated once, where it is written, and the copy evaluates it
-- again at every application.  Each is a lambda, a name or a partial
-- application of a name to atoms, so evaluating it has no effect, allocates
-- nothing that a reader can observe, and reads only the locals the copy
-- receives.  A lambda that reads a dictionary its caller was given, or assigns
-- a local, is not specialized on.  Each parameter that carries a free local
-- keeps that local's binder id, so the copy's parameters have the local's
-- runtime type; a value whose free local the caller binds more than once, under
-- different ids, is not specialized on.
--
-- A local function of a copied function that reads no local but its own
-- parameters becomes one top-level function with a name of its own, which every
-- copy calls, as GHC floats a closed binding out: copies differ only in what
-- reads the value.
--
-- Identical values reuse one copy.  The copies are bounded by `maxCopyBody`
-- nodes of the function's body and `maxCopiedNodes` nodes in all, and are never
-- scanned for further calls.

-- Every call of [prog] that passes a known function in a static position calls
-- a copy of its callee specialized on that function.  [noInline] names the
-- functions an `@noinline` attribute marks.
export
specializeStaticArgs : List String -> CProgram -> CProgram
specializeStaticArgs noInline (prog@(CProgram binds ca ct impls mc facts)) =
  match facts.factSymbolOrigins
    None => prog
    Some origins =>
      let made = Ref Made {
        workers = [],
        byKey = omEmpty,
        copied = 0,
        copiedFrom = omEmpty,
        sources = omEmpty,
        caller = "",
        site = "",
        callers = omEmpty,
        tag = unitTag facts.factLinked,
      }
      let linked = facts.factLinked
      let reads = foreignReads binds impls
      let table =
        fold (foreignTarget linked) (targetTable noInline binds impls) reads
      let known = ArgFacts {
        afArities = fold (foreignArity linked) (arityTable binds) reads,
        afWork = occurrenceWork prog,
      }
      let rewritten = map (rewriteBind table known made facts) binds
      let entries = map (rewriteEntry table known made facts) impls
      let floated =
        flatMap
          (key =>
            map
              (b => (b, [key, key]))
              (optionOr [] (map (t => t.tgFloated) (omLookup key table))))
          (omKeys (!made).copiedFrom)
      let copies =
        map
          (w =>
            let name = bindName w
            let source = optionOr "" (omLookup name (!made).sources)
            match omLookup name (!made).callers
              Some caller if caller /= "" => (w, [source, caller])
              _ => (w, [source]))
          (reverse (!made).workers)
      let workers = floated ++ copies
      let functions =
        fold
          (acc (worker, from) =>
            let name = bindName worker
            omInsert
              name
              (GeneratedOrigin "static-argument-worker" (name :: from))
              acc)
          origins.functions
          workers
      CProgram (rewritten ++ map fst workers) ca ct entries mc { facts |
        factSymbolOrigins = Some ({ origins | functions = functions }),
      }

-- A name or an instance's method the program reads.
data Read = ReadName String | ReadRow String String

-- Every top-level name and closed method occurrence in [binds] and [impls].
foreignReads : List CBind -> List CImplEntry -> List Read
foreignReads binds impls =
  let fromBinds =
    fold
      (acc (CBind _ clauses _ _) =>
        fold
          (inner (CClause _ body) => foldExpr noteRead inner body)
          acc
          clauses)
      []
      binds
  fold (acc ent => foldExpr noteRead acc (snd (entryParts ent))) fromBinds impls

noteRead : List Read -> CExpr -> List Read
noteRead acc (CVar f _) = ReadName f :: acc
noteRead acc (CMethod m ev) = match ev.meDispatch
  RKey word _ _ => ReadRow m word :: acc
  _ => acc
noteRead acc _ = acc

-- [table] with the target another unit's function or method row is, when the
-- program holds none of that key and the unit exposes its body
-- (`core_ir.linkedBody`).  A copy another unit made is no target: a copy
-- of it would bind `freeParam` names it already binds, and a whole program
-- never copies a copy either.
foreignTarget : LinkedRows -> OrdMap Target -> Read -> OrdMap Target
foreignTarget linked table (ReadName f) =
  if omHasKey f table || startsWith copyPrefix f then
    table
  else match linkedBody linked f
    Some (CBind _ clauses _ _) =>
      addTarget (unitTag linked) f (SelfBind f) clauses table
    None => table
foreignTarget linked table (ReadRow m word) =
  let key = rowKey m word
  if omHasKey key table then
    table
  else match linkedEntryBody linked (entryArityKey m word)
    Some row =>
      addTarget
        (unitTag linked)
        key
        (SelfEntry m word)
        (map entryClause row)
        table
    None => table

foreignArity : LinkedRows -> OrdMap Int -> Read -> OrdMap Int
foreignArity linked arities (ReadName f) =
  if omHasKey f arities then
    arities
  else match omLookup f linked.linkedTables.ltArities
    Some arity => omInsert f arity arities
    None => arities
foreignArity _ arities (ReadRow _ _) = arities

-- The largest function body, in nodes, that is copied.
maxCopyBody : Int
maxCopyBody = 120

-- The most nodes the copies of one program may add.
maxCopiedNodes : Int
maxCopiedNodes = 262144

-- ── the functions ─────────────────────────────────────────────────────────

-- How a function refers to itself: a top-level name, or a method at one
-- instance.
data SelfRef = SelfBind String | SelfEntry String String

-- A function some parameter of which is static: its clauses, its arity, and
-- the parameters that qualify.
data Target = Target {
  tgName : String,
  tgSelf : SelfRef,
  tgClauses : List CClause,
  tgArity : Int,
  tgStatic : List Int,
  tgFloated : List CBind,
}

-- The qualifying functions, keyed by top-level name and by `rowKey`.
targetTable : List String -> List CBind -> List CImplEntry -> OrdMap Target
targetTable noInline binds impls =
  let denied = omFromNames noInline omEmpty
  let fromBinds =
    fold
      (acc (CBind name clauses _ _) =>
        if omHasKey name denied then
          acc
        else
          addTarget "" name (SelfBind name) clauses acc)
      omEmpty
      binds
  fold
    (acc (key, row) => match row
      first :: _ =>
        addTarget
          ""
          key
          (SelfEntry (entryMethod first) (entryKey first))
          (map entryClause row)
          acc
      [] => acc)
    fromBinds
    (entryRows impls)

-- [salt] goes into the names of the target's floated locals: `""` for a
-- target of the program's own, whose key no other program holds.
addTarget : String ->
  String ->
  SelfRef ->
  List CClause ->
  OrdMap Target ->
  OrdMap Target
addTarget salt key self clauses acc = match sharedArity clauses
  Some arity =>
    let size = fold (n (CClause _ body) => n + nodeCount body) 0 clauses
    let static =
      if size > maxCopyBody || any dictClause clauses then
        []
      else
        filter (staticAt self arity clauses) [0..arity]
    if isEmpty static then
      acc
    else
      let (floatedClauses, floated) = floatClosed (key ++ salt) clauses
      omInsert
        key
        Target {
          tgName = key,
          tgSelf = self,
          tgClauses = floatedClauses,
          tgArity = arity,
          tgStatic = static,
          tgFloated = floated,
        }
        acc
  None => acc

-- [clauses] with each closed local function moved out, and those functions,
-- renamed with a digest of [key] so that no two targets' names meet.
floatClosed : String -> List CClause -> (List CClause, List CBind)
floatClosed key clauses =
  let tag = stringSlice 0 8 (sha256Hex key)
  let floated = Ref []
  let out =
    map
      ((CClause pats body) =>
        CClause
          pats
          (rewriteExprScoped
            (floatGroup tag floated)
            (bindPats pats omEmpty)
            body))
      clauses
  (out, reverse !floated)

floatGroup : String -> Ref (List CBind) -> OrdMap Unit -> CExpr -> CExpr
floatGroup tag floated scope (e@(CLetGroup binds _)) =
  let siblings = map bindName binds
  let moving = map bindName (filter (closedMember scope siblings) binds)
  if isEmpty moving then
    e
  else
    let floatName x = "\{x}$f\{tag}"
    let names = map floatName moving
    match (renameBinders
      (x => if elem x moving then Some (floatName x) else None)
      e)
      CLetGroup binds2 body2 =>
        let (out, stay) = partition (b => elem (bindName b) names) binds2
        floated := reverse out ++ !floated
        if isEmpty stay then body2 else CLetGroup stay body2
      other => other
floatGroup _ _ _ e = e

-- A local function that reads no name [scope] binds and no sibling but itself,
-- and no dictionary but its own parameters.
closedMember : OrdMap Unit -> List String -> CBind -> Bool
closedMember scope siblings (CBind name clauses _ _) =
  all
    ((CClause pats body) =>
      let params = flatMap patBinders pats
      all
          (x => x == name || not (omHasKey x scope || elem x siblings))
          (freeNames params body)
        && not (readsDictionaryBesides params body))
    clauses

readsDictionaryBesides : List String -> CExpr -> Bool
readsDictionaryBesides params body =
  foldExpr
    (acc e =>
      acc
        || (match e
          CMethod _ ev =>
            any
              (r => any (n => not (elem n params)) (givenNames r))
              (ev.meDispatch :: ev.mePrereqs ++ ev.meContext)
          CDict _ routes =>
            any (r => any (n => not (elem n params)) (givenNames r)) routes
          _ => False))
    False
    body

dictClause : CClause -> Bool
dictClause (CClause pats _) = leadingDictParams pats > 0

sharedArity : List CClause -> Option Int
sharedArity ((CClause pats _) :: rest) =
  let arity = length pats
  if arity > 0 && all (c => clauseArity c == arity) rest then
    Some arity
  else
    None
sharedArity [] = None

clauseArity : CClause -> Int
clauseArity (CClause pats _) = length pats

-- Each method's entries at one instance, one per clause in program order,
-- keyed by `rowKey`.  A re-export can list a clause twice; the repeat is never
-- reached, in the copy as in the row.
entryRows : List CImplEntry -> List (String, List CImplEntry)
entryRows impls =
  let grouped =
    fold
      (acc ent =>
        let key = rowKey (entryMethod ent) (entryKey ent)
        omInsert key (ent :: optionOr [] (omLookup key acc)) acc)
      omEmpty
      impls
  map
    (key => (key, reverse (optionOr [] (omLookup key grouped))))
    (omKeys grouped)

rowKey : String -> String -> String
rowKey method word = "$row\{lenKey word}\{method}"

-- Whether parameter [p] is static in every clause, and some clause applies it
-- in a loop: the clause recurses, or a local function applies it.
staticAt : SelfRef -> Int -> List CClause -> Int -> Bool
staticAt self arity clauses p =
  any (readsParam p) clauses && staticByAudit self arity clauses p

-- The body of this clause reads a name its parameter [p] binds.  A parameter no clause
-- reads is applied by none, so it is never static, and the audit, which builds the
-- scope of every other parameter, is made for the read ones alone.
readsParam : Int -> CClause -> Bool
readsParam p (CClause pats body) = match get p pats
  Some (PVar v _ _) => foldExpr (acc e => acc || isVarNamed v e) False body
  _ => False

isVarNamed : String -> CExpr -> Bool
isVarNamed v (CVar x _) = x == v
isVarNamed _ _ = False

staticByAudit : SelfRef -> Int -> List CClause -> Int -> Bool
staticByAudit self arity clauses p =
  let audits = map (clauseAudit self arity p) clauses
  all (a => a.auOk) audits
    && any (a => a.auApplied && (a.auRecursive || a.auLocal)) audits

-- What one clause does with parameter [p].
data Audit = Audit {
  auOk : Bool,
  auRecursive : Bool,
  auApplied : Bool,
  auLocal : Bool,
}

clauseAudit : SelfRef -> Int -> Int -> CClause -> Audit
clauseAudit self arity p (CClause pats body) = match get p pats
  Some (PVar v _ _) =>
    let counts = Ref Counts {
      reads = 0,
      heads = 0,
      passes = 0,
      selfRefs = 0,
      selfCalls = 0,
      bad = False,
    }
    let _ =
      rewriteExprScoped
        (countSite self arity p v counts)
        (bindPats (removeAt p pats) omEmpty)
        body
    let c = !counts
    Audit {
      auOk =
        not c.bad && c.reads == c.heads + c.passes && c.selfRefs == c.selfCalls,
      auRecursive = c.selfCalls > 0,
      auApplied = c.heads > 0,
      auLocal = appliedLocally v body,
    }
  Some PWild =>
    let refs = Ref 0
    let _ =
      rewriteExprScoped
        (scope e =>
          if isSelfRef self scope e then refs := !refs + 1
          e)
        (bindPats pats omEmpty)
        body
    Audit {
      auOk = !refs == 0,
      auRecursive = False,
      auApplied = False,
      auLocal = False,
    }
  _ => Audit {
    auOk = False,
    auRecursive = False,
    auApplied = False,
    auLocal = False,
  }

-- A local function in [body] applies [v].  A binder that reuses the name is not
-- told apart: the answer only says where a copy pays.
appliedLocally : String -> CExpr -> Bool
appliedLocally v body =
  foldExpr
    (acc e =>
      acc
        || (match e
          CLetGroup binds _ => any (bindApplies v) binds
          _ => False))
    False
    body

bindApplies : String -> CBind -> Bool
bindApplies v (CBind _ clauses _ _) =
  any
    ((CClause _ b) =>
      foldExpr
        (acc e =>
          acc
            || (match e
              CApp (CVar x _) _ _ => x == v
              _ => False))
        False
        b)
    clauses

data Counts = Counts {
  reads : Int,
  heads : Int,
  passes : Int,
  selfRefs : Int,
  selfCalls : Int,
  bad : Bool,
}

-- Counts one node: a read of [v], an application headed by it, a recursive call
-- that passes it on, and a reference to the function itself.  The walk is
-- bottom-up and starts without [v] in scope, so [v] in scope means an inner
-- binder reuses the name.
countSite : SelfRef ->
  Int ->
  Int ->
  String ->
  Ref Counts ->
  OrdMap Unit ->
  CExpr ->
  CExpr
countSite self arity p v counts scope e =
  let c = !counts
  let visible = not (omHasKey v scope)
  let next = match e
    CVar x _ if x == v && visible => { c | reads = c.reads + 1 }
    CApp (CVar x _) _ _ if x == v && visible => { c | heads = c.heads + 1 }
    CApp head args _ if isSelfRef self scope head =>
      if length args == arity && passesOn v visible (get p args) then
        { c | passes = c.passes + 1, selfCalls = c.selfCalls + 1 }
      else
        { c | bad = True }
    _ => c
  counts :=
    if isSelfRef self scope e then
      { next | selfRefs = next.selfRefs + 1 }
    else
      next
  e

passesOn : String -> Bool -> Option CExpr -> Bool
passesOn v visible (Some (CVar x _)) = visible && x == v
passesOn _ _ _ = False

-- [e] names the function itself.
isSelfRef : SelfRef -> OrdMap Unit -> CExpr -> Bool
isSelfRef (SelfBind name) scope (CVar x _) = x == name && not (omHasKey x scope)
isSelfRef (SelfEntry method word) _ (CMethod m ev) =
  m == method && closedEvidence ev && instanceWord ev.meDispatch == Some word
isSelfRef _ _ _ = False

-- Evidence that selects its instance statically and supplies no dictionary.
closedEvidence : MethodEvidence -> Bool
closedEvidence ev = match ev.meDispatch
  RKey _ _ _ => isEmpty ev.mePrereqs && isEmpty ev.meContext
  _ => False

-- What tells a known function from an expression that computes one.
data ArgFacts = ArgFacts { afArities : OrdMap Int, afWork : OccurrenceWork }

-- The clause arity of each top-level function.
arityTable : List CBind -> OrdMap Int
arityTable binds =
  fold
    (acc (CBind name clauses _ _) => match clauses
      (CClause pats _) :: _ => omInsert name (length pats) acc
      [] => acc)
    omEmpty
    binds

-- ── the call sites ────────────────────────────────────────────────────────

-- The copies made so far, newest first, each made once per `copyKey`.
data Made = Made {
  workers : List CBind,
  byKey : OrdMap String,
  copied : Int,
  copiedFrom : OrdMap Unit,
  sources : OrdMap String,
  -- The owner of the code being rewritten (a top-level function's name, or the
  -- `moduleOwner` of an impl entry's module), a word that tells it from every
  -- other function and entry, and for each copy the owner that first asked for
  -- it.
  caller : String,
  site : String,
  callers : OrdMap String,
  -- what a copy's key ends with (`core_ir.unitTag`)
  tag : String,
}

-- A known function passed in a static position: what each application of the
-- parameter becomes, with its free locals named `$sa0`, `$sa1`, … in order, and
-- those locals with their binder ids.
data Value = Value { vaTemplate : CExpr, vaFree : List (String, BinderId) }

rewriteBind : OrdMap Target ->
  ArgFacts ->
  Ref Made ->
  DeclFacts ->
  CBind ->
  CBind
rewriteBind table known made facts (b@(CBind name clauses site bid)) =
  made := { !made | caller = name, site = name }
  let ids = binderIds facts (CProgram [b] [] [] [] [] facts)
  CBind
    name
    (map
      ((CClause pats body) =>
        CClause
          pats
          (rewriteExprScoped
            (rewriteSite table known made ids)
            (bindPats pats omEmpty)
            body))
      clauses)
    site
    bid

rewriteEntry : OrdMap Target ->
  ArgFacts ->
  Ref Made ->
  DeclFacts ->
  CImplEntry ->
  CImplEntry
rewriteEntry table known made facts ent =
  made := { !made |
    caller = match implOwner facts (entryKey ent)
      Some mid => moduleOwner mid
      None => "",
    site = "impl \{lenKey (entryKey ent)}\{entryMethod ent}",
  }
  let alone = CProgram [] [] [] [ent] [] facts
  let ids = binderIds facts alone
  match rewriteProgramScoped (rewriteSite table known made ids) alone
    CProgram _ _ _ [out] _ _ => out
    _ => ent

-- Each local binder's id, or `None` when the name is bound under two ids.
binderIds : DeclFacts -> CProgram -> OrdMap (Option BinderId)
binderIds _ prog =
  let seen = Ref omEmpty
  let _ =
    mapProgramBinders
      (site x bid =>
        match site
          PatternBinder _ =>
            seen := match omLookup x !seen
              None => omInsert x (Some bid) !seen
              Some (Some old) if old == bid => !seen
              Some _ => omInsert x None !seen
          _ => ()
        bid)
      prog
  !seen

-- A call whose only argument is a value with no free locals stays: its copy
-- would take no parameters, and a binding with none is a value computed at
-- start-up, not a function to call.
rewriteSite : OrdMap Target ->
  ArgFacts ->
  Ref Made ->
  OrdMap (Option BinderId) ->
  OrdMap Unit ->
  CExpr ->
  CExpr
rewriteSite table known made ids scope (e@(CApp head args site)) =
  match targetAt table scope head
    Some tgt if length args
      == tgt.tgArity => match firstValue known ids scope args tgt.tgStatic
      Some (_, value) if length args == 1 && isEmpty value.vaFree => e
      Some (p, value) => match workerFor made tgt p value
        Some worker =>
          CApp
            (CVar worker AGlobal)
            (removeAt p args ++ map (fv => CVar (fst fv) AGlobal) value.vaFree)
            site
        None => e
      None => e
    _ => e
rewriteSite _ _ _ _ _ e = e

targetAt : OrdMap Target -> OrdMap Unit -> CExpr -> Option Target
targetAt table scope (CVar f _) =
  if omHasKey f scope then None else omLookup f table
targetAt table _ (CMethod m ev) = match ev.meDispatch
  RKey word _ _ if closedEvidence ev => omLookup (rowKey m word) table
  _ => None
targetAt _ _ _ = None

firstValue : ArgFacts ->
  OrdMap (Option BinderId) ->
  OrdMap Unit ->
  List CExpr ->
  List Int ->
  Option (Int, Value)
firstValue known ids scope args positions = go positions
  where
    go (p :: rest) = match get p args
      Some arg => match knownValue known ids scope arg
        Some value => Some (p, value)
        None => go rest
      None => go rest
    go [] = None

-- The known function [arg] is, when it is one.
knownValue : ArgFacts ->
  OrdMap (Option BinderId) ->
  OrdMap Unit ->
  CExpr ->
  Option Value
knownValue _ ids scope (lam@(CLam _ _)) =
  if readsGivenOrAssigns lam then None else closeOver ids scope lam
knownValue known _ scope (e@(CVar f _)) =
  if omHasKey f scope then
    None
  else match omLookup f known.afArities
    Some arity if arity > 0 => Some Value { vaTemplate = e, vaFree = [] }
    _ => None
knownValue known ids scope (e@(CApp (CVar f _) partial _)) =
  if omHasKey f scope || not (all isAtom partial) then
    None
  else match omLookup f known.afArities
    Some arity if arity > length partial => closeOver ids scope e
    _ => None
knownValue known _ _ (e@(CMethod _ ev)) =
  if closedEvidence ev
    && ev.meArity > 0
    && not (occurrenceRuns known.afWork e) then
    Some Value { vaTemplate = e, vaFree = [] }
  else
    None
knownValue _ _ _ _ = None

isAtom : CExpr -> Bool
isAtom (CVar _ _) = True
isAtom (CLit _) = True
isAtom _ = False

readsGivenOrAssigns : CExpr -> Bool
readsGivenOrAssigns e = foldExpr (acc n => acc || givenOrAssign n) False e

givenOrAssign : CExpr -> Bool
givenOrAssign (CMethod _ ev) =
  not (isEmpty (givenNames ev.meDispatch))
    || any (r => not (isEmpty (givenNames r))) (ev.mePrereqs ++ ev.meContext)
givenOrAssign (CDict _ routes) = any (r => not (isEmpty (givenNames r))) routes
givenOrAssign (CBlock stmts) = any isAssign stmts
givenOrAssign _ = False

isAssign : CStmt -> Bool
isAssign (CSAssign _ _) = True
isAssign _ = False

-- [e] with its free locals renamed `$sa0`, `$sa1`, … in order of first read,
-- when the caller binds each of them under one id.  A local constrained
-- function is read through its `CDict` occurrence, which names it and not a
-- value a parameter can carry, so [e] must not read one.
closeOver : OrdMap (Option BinderId) -> OrdMap Unit -> CExpr -> Option Value
closeOver ids scope e = do
  let locals = filter (x => omHasKey x scope) (dedup (reverse (freeNames [] e)))
  free <- if readsLocalDict locals e then
    None
  else
    traverse (localId ids) locals
  let renames =
    fold
      (acc (i, (x, _)) => omInsert x (freeParam i) acc)
      omEmpty
      (indexed free)
  Some Value { vaTemplate = renameFree renames e, vaFree = free }

readsLocalDict : List String -> CExpr -> Bool
readsLocalDict locals e =
  let names = omFromNames locals omEmpty
  foldExpr (acc n => acc || dictOf names n) False e

dictOf : OrdMap Unit -> CExpr -> Bool
dictOf names (CDict f _) = omHasKey f names
dictOf _ _ = False

localId : OrdMap (Option BinderId) -> String -> Option (String, BinderId)
localId ids x = match omLookup x ids
  Some (Some bid) => Some (x, bid)
  _ => None

freeParam : Int -> String
freeParam i = "$sa\{intToString i}"

-- [e] with each read of a name [renames] maps, that no binder of [e] binds,
-- replaced by its new name.
renameFree : OrdMap String -> CExpr -> CExpr
renameFree renames e =
  rewriteExprScoped
    (scope n => match n
      CVar x addr if not (omHasKey x scope) =>
        CVar (optionOr x (omLookup x renames)) addr
      _ => n)
    omEmpty
    e

-- ── the copies ────────────────────────────────────────────────────────────

-- The copy of [tgt] specialized on [value] at parameter [p], made unless the
-- copy budget is spent.
workerFor : Ref Made -> Target -> Int -> Value -> Option String
workerFor made tgt p value =
  let m = !made
  let key = copyKey tgt p value
  match omLookup key m.byKey
    Some name => Some name
    None =>
      let name = freeName tgt m.sources (siteKey tgt p value m.site ++ m.tag)
      let tag = stringSlice 8 24 name
      let worker =
        CBind
          name
          (map
            (c => localsApart tag (copyClause tgt p value name c))
            tgt.tgClauses)
          noDeclLoc
          noBinderId
      let size = workerSize worker
      if m.copied + size > maxCopiedNodes then
        None
      else
        made := { m |
          workers = worker :: m.workers,
          copiedFrom = omInsert tgt.tgName () m.copiedFrom,
          sources = omInsert name tgt.tgName m.sources,
          callers = omInsert name m.caller m.callers,
          byKey = omInsert key name m.byKey,
          copied = m.copied + size,
        }
        Some name

-- The first name for [key] that no copy in [sources] has.  Two values with one
-- `siteKey` differ in where they can stop the program, and a name made from a
-- source line would change with every edit above it, so the later copy is told
-- apart by a number.
freeName : Target -> OrdMap String -> String -> String
freeName tgt sources key = go 1
  where
    go n =
      let name =
        copyName tgt (if n == 1 then key else "\{key}#\{intToString n}")
      if omHasKey name sources then go (n + 1) else name

-- A copy's name is its function's name and a digest of its key.
copyName : Target -> String -> String
copyName tgt key =
  "\{copyPrefix}\{stringSlice 0 16 (sha256Hex key)}$\{selfLabel tgt.tgSelf}"

copyPrefix : String
copyPrefix = "$static$"

-- The name a copy carries after its digest: the function's, or the method's.
selfLabel : SelfRef -> String
selfLabel (SelfBind name) = name
selfLabel (SelfEntry method _) = method

-- A value as a key holds it.  The routes are written whole: `Ord (Pair Int Text)`
-- and `Ord (Pair Text Int)` name one instance and differ in the dictionaries it
-- is given.
valueSexp : Value -> String
valueSexp value = cexprSexp faithfulSexpMode value.vaTemplate

-- Where a value can stop the program, which its error message names and the
-- dump leaves out.
valuePlaces : Value -> String
valuePlaces value =
  joinWith "" (foldExpr (acc e => raisePlaces e ++ acc) [] value.vaTemplate)

raisePlaces : CExpr -> List String
raisePlaces (CBinPrim op _ _ tag site)
  | elem op ["/", "%"] || checksOverflow op tag = [placeKey site]
raisePlaces (CUnOp op _ tag site)
  | checksOverflow op tag = [placeKey site]
raisePlaces (CApp (CVar name _) _ (call@(CallSite _ _ site)))
  | isSited call && elem name abortingExterns = [placeKey site]
raisePlaces (CLetGroup binds _) = map bindPlace binds
raisePlaces (CDecision _ _ tree) = missPlace tree
raisePlaces _ = []

-- `Int` arithmetic stops at an overflow; every other numeric type's goes on.
checksOverflow : String -> String -> Bool
checksOverflow op tag = elem op ["+", "-", "*"] && elem tag ["", "Int"]

-- A call that no clause of a local function accepts names the function's place.
bindPlace : CBind -> String
bindPlace (CBind _ _ site _) = placeKey site

-- Every miss of one decision tree raises the same error.
missPlace : CTree -> List String
missPlace (CTFail (NoArm site)) = [placeKey site]
missPlace (CTFail (LetRefuted site)) = [placeKey site]
missPlace (CTFail (VariantMiss site _)) = [placeKey site]
missPlace (CTLeaf _) = []
missPlace (CTGuard _ onFail) = missPlace onFail
missPlace (CTDrop rest) = missPlace rest
missPlace (CTSwitch branches fallback) = match missPlace fallback
  [] => take 1 (flatMap branchPlace branches)
  place => place

branchPlace : CTBranch -> List String
branchPlace (CTBranch _ tree) = missPlace tree

placeKey : Loc -> String
placeKey (Loc file line column _ _) =
  "@\{lenKey file}\{intToString line}:\{intToString column}"

-- Two values reuse a copy when they are the same expression, stopping the
-- program at the same places, with the same free locals' binder ids.
copyKey : Target -> Int -> Value -> String
copyKey tgt p value =
  let ids = joinWith "," (map (fv => bidKey (snd fv)) value.vaFree)
  "\{lenKey tgt.tgName}\{intToString p}|\{ids}|\{valueSexp value}\{valuePlaces value}"

-- What a copy is named from.  A binder id is an ordinal over the whole program,
-- so a name made from `copyKey` would change in every later module when an
-- earlier one gains a binder.  [site] and the free locals' names say the same
-- thing where they are read: a value is specialized on only when its function
-- binds each of those names once.  A value with no free local has no site, so
-- its copy keeps one name wherever it is asked for.
siteKey : Target -> Int -> Value -> String -> String
siteKey tgt p value site = match value.vaFree
  [] => "\{lenKey tgt.tgName}\{intToString p}||\{valueSexp value}"
  free =>
    let names = joinWith "" (map (fv => lenKey (fst fv)) free)
    "\{lenKey tgt.tgName}\{intToString p}|\{lenKey site}\{names}|\{valueSexp value}"

bidKey : BinderId -> String
bidKey (BinderId file n) = "\{lenKey file}\{intToString n}"

workerSize : CBind -> Int
workerSize (CBind _ clauses _ _) =
  fold (n (CClause _ body) => n + nodeCount body) 0 clauses

-- One clause of the copy: parameter [p] dropped, the free locals' parameters
-- appended, and the body's applications of the parameter and recursive calls
-- rewritten.
copyClause : Target -> Int -> Value -> String -> CClause -> CClause
copyClause tgt p value worker (CClause pats body) =
  let extra =
    map
      (iv => match iv
        (i, (_, bid)) => PVar (freeParam i) noDeclLoc bid)
      (indexed value.vaFree)
  let kept = removeAt p pats
  match get p pats
    Some (PVar v _ _) =>
      let copies = Ref 0
      CClause
        (kept ++ extra)
        (rewriteExprScoped
          (copySite tgt p value worker v copies)
          (bindPats (kept ++ extra) omEmpty)
          body)
    _ => CClause (kept ++ extra) body

-- The clause with each local function's name given the copy's digest [tag]: a
-- name the program defines twice is not lifted (`core_opt_lift`), and the
-- function a copy was made from defines the same ones.
localsApart : String -> CClause -> CClause
localsApart tag (clause@(CClause pats body)) =
  let locals =
    foldExpr
      (acc e => match e
        CLetGroup binds _ => map bindName binds ++ acc
        _ => acc)
      []
      body
  if isEmpty locals then
    clause
  else
    CClause
      pats
      (renameBinders
        (x => if elem x locals then Some "\{x}$\{tag}" else None)
        body)

copySite : Target ->
  Int ->
  Value ->
  String ->
  String ->
  Ref Int ->
  OrdMap Unit ->
  CExpr ->
  CExpr
copySite _ _ value _ v copies scope (CApp (CVar x _) args site)
  | x == v && not (omHasKey v scope) =
    applied (instance copies value.vaTemplate) args site
copySite tgt p value worker _ _ scope (CApp head args site)
  | isSelfRef tgt.tgSelf scope head =
    CApp
      (CVar worker AGlobal)
      (removeAt p args
        ++ map (iv => CVar (freeParam (fst iv)) AGlobal) (indexed value.vaFree))
      site
copySite _ _ _ _ _ _ _ e = e

-- The value at one application, a lambda's binders renamed apart from every
-- other copy's.
instance : Ref Int -> CExpr -> CExpr
instance copies (lam@(CLam _ _)) =
  let n = !copies
  copies := n + 1
  renameBinders (x => Some "\{x}$sa\{intToString n}") lam
instance _ e = e

-- [value] applied to [args]: a partial application takes them after its own.
applied : CExpr -> List CExpr -> CallSite -> CExpr
applied (CApp f partial _) args site = CApp f (partial ++ args) site
applied f args site = CApp f args site
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" true) (mem "Loc" true) (mem "Pat" true) (mem "Route" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "BinderSite" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CImplEntry" false) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "CallSite" true) (mem "DeclFacts" true) (mem "FailSite" true) (mem "LinkedRows" true) (mem "LinkedTables" true) (mem "MethodEvidence" true) (mem "unitTag" false) (mem "entryArityKey" false) (mem "entryKey" false) (mem "entryParts" false) (mem "entryMethod" false) (mem "implOwner" false) (mem "givenNames" false) (mem "instanceWord" false) (mem "leadingDictParams" false) (mem "linkedBody" false) (mem "linkedEntryBody" false) (mem "mapProgramBinders" false))))
(DUse false (UseGroup ("ir" "core_ir_sexp") ((mem "cexprSexp" false) (mem "faithfulSexpMode" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "abortingExterns" false) (mem "entryClause" false) (mem "isSited" false))))
(DUse false (UseGroup ("ir" "occurrence_work") ((mem "OccurrenceWork" false) (mem "occurrenceWork" false) (mem "occurrenceRuns" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "nodeCount" false) (mem "patBinders" false) (mem "renameBinders" false) (mem "rewriteExprScoped" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "indexed" false) (mem "partition" false) (mem "removeAt" false) (mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "joinWith" false) (mem "lenKey" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true) (mem "moduleOwner" false))))
(DTypeSig true "specializeStaticArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "specializeStaticArgs" ((PVar "noInline") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "made") (EApp (EVar "Ref") (ERecordCreate "Made" ((fa "workers" (EListLit)) (fa "byKey" (EVar "omEmpty")) (fa "copied" (ELit (LInt 0))) (fa "copiedFrom" (EVar "omEmpty")) (fa "sources" (EVar "omEmpty")) (fa "caller" (ELit (LString ""))) (fa "site" (ELit (LString ""))) (fa "callers" (EVar "omEmpty")) (fa "tag" (EApp (EVar "unitTag") (EFieldAccess (EVar "facts") "factLinked"))))))) (DoLet false false (PVar "linked") (EFieldAccess (EVar "facts") "factLinked")) (DoLet false false (PVar "reads") (EApp (EApp (EVar "foreignReads") (EVar "binds")) (EVar "impls"))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "foreignTarget") (EVar "linked"))) (EApp (EApp (EApp (EVar "targetTable") (EVar "noInline")) (EVar "binds")) (EVar "impls"))) (EVar "reads"))) (DoLet false false (PVar "known") (ERecordCreate "ArgFacts" ((fa "afArities" (EApp (EApp (EApp (EVar "fold") (EApp (EVar "foreignArity") (EVar "linked"))) (EApp (EVar "arityTable") (EVar "binds"))) (EVar "reads"))) (fa "afWork" (EApp (EVar "occurrenceWork") (EVar "prog")))))) (DoLet false false (PVar "rewritten") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "rewriteBind") (EVar "table")) (EVar "known")) (EVar "made")) (EVar "facts"))) (EVar "binds"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "rewriteEntry") (EVar "table")) (EVar "known")) (EVar "made")) (EVar "facts"))) (EVar "impls"))) (DoLet false false (PVar "floated") (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EListLit (EVar "key") (EVar "key"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EFieldAccess (EVar "t") "tgFloated"))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "table"))))))) (EApp (EVar "omKeys") (EFieldAccess (EUnOp "!" (EVar "made")) "copiedFrom")))) (DoLet false false (PVar "copies") (EApp (EApp (EVar "map") (ELam ((PVar "w")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "w"))) (DoLet false false (PVar "source") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EUnOp "!" (EVar "made")) "sources")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EUnOp "!" (EVar "made")) "callers")) (arm (PCon "Some" (PVar "caller")) ((GBool (EBinOp "/=" (EVar "caller") (ELit (LString ""))))) (ETuple (EVar "w") (EListLit (EVar "source") (EVar "caller")))) (arm PWild () (ETuple (EVar "w") (EListLit (EVar "source"))))))))) (EApp (EVar "reverse") (EFieldAccess (EUnOp "!" (EVar "made")) "workers")))) (DoLet false false (PVar "workers") (EBinOp "++" (EVar "floated") (EVar "copies"))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "worker") (PVar "from"))) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "worker"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "static-argument-worker"))) (EBinOp "::" (EVar "name") (EVar "from")))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "workers"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "rewritten") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "workers")))) (EVar "ca")) (EVar "ct")) (EVar "entries")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))))))))
(DData Private "Read" () ((variant "ReadName" (ConPos (TyCon "String"))) (variant "ReadRow" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "foreignReads" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "Read")))))
(DFunDef false "foreignReads" ((PVar "binds") (PVar "impls")) (EBlock (DoLet false false (PVar "fromBinds") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "noteRead")) (EVar "inner")) (EVar "body")))) (EVar "acc")) (EVar "clauses")))) (EListLit)) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "ent")) (EApp (EApp (EApp (EVar "foldExpr") (EVar "noteRead")) (EVar "acc")) (EApp (EVar "snd") (EApp (EVar "entryParts") (EVar "ent")))))) (EVar "fromBinds")) (EVar "impls")))))
(DTypeSig false "noteRead" (TyFun (TyApp (TyCon "List") (TyCon "Read")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Read")))))
(DFunDef false "noteRead" ((PVar "acc") (PCon "CVar" (PVar "f") PWild)) (EBinOp "::" (EApp (EVar "ReadName") (EVar "f")) (EVar "acc")))
(DFunDef false "noteRead" ((PVar "acc") (PCon "CMethod" (PVar "m") (PVar "ev"))) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" (PVar "word") PWild PWild) () (EBinOp "::" (EApp (EApp (EVar "ReadRow") (EVar "m")) (EVar "word")) (EVar "acc"))) (arm PWild () (EVar "acc"))))
(DFunDef false "noteRead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "foreignTarget" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyCon "Read") (TyApp (TyCon "OrdMap") (TyCon "Target"))))))
(DFunDef false "foreignTarget" ((PVar "linked") (PVar "table") (PCon "ReadName" (PVar "f"))) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "table")) (EApp (EApp (EVar "startsWith") (EVar "copyPrefix")) (EVar "f"))) (EVar "table") (EMatch (EApp (EApp (EVar "linkedBody") (EVar "linked")) (EVar "f")) (arm (PCon "Some" (PCon "CBind" PWild (PVar "clauses") PWild PWild)) () (EApp (EApp (EApp (EApp (EApp (EVar "addTarget") (EApp (EVar "unitTag") (EVar "linked"))) (EVar "f")) (EApp (EVar "SelfBind") (EVar "f"))) (EVar "clauses")) (EVar "table"))) (arm (PCon "None") () (EVar "table")))))
(DFunDef false "foreignTarget" ((PVar "linked") (PVar "table") (PCon "ReadRow" (PVar "m") (PVar "word"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "rowKey") (EVar "m")) (EVar "word"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "table")) (EVar "table") (EMatch (EApp (EApp (EVar "linkedEntryBody") (EVar "linked")) (EApp (EApp (EVar "entryArityKey") (EVar "m")) (EVar "word"))) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EApp (EApp (EVar "addTarget") (EApp (EVar "unitTag") (EVar "linked"))) (EVar "key")) (EApp (EApp (EVar "SelfEntry") (EVar "m")) (EVar "word"))) (EApp (EApp (EVar "map") (EVar "entryClause")) (EVar "row"))) (EVar "table"))) (arm (PCon "None") () (EVar "table")))))))
(DTypeSig false "foreignArity" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "Read") (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "foreignArity" ((PVar "linked") (PVar "arities") (PCon "ReadName" (PVar "f"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "arities")) (EVar "arities") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EFieldAccess (EVar "linked") "linkedTables") "ltArities")) (arm (PCon "Some" (PVar "arity")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (EVar "arity")) (EVar "arities"))) (arm (PCon "None") () (EVar "arities")))))
(DFunDef false "foreignArity" (PWild (PVar "arities") (PCon "ReadRow" PWild PWild)) (EVar "arities"))
(DTypeSig false "maxCopyBody" (TyCon "Int"))
(DFunDef false "maxCopyBody" () (ELit (LInt 120)))
(DTypeSig false "maxCopiedNodes" (TyCon "Int"))
(DFunDef false "maxCopiedNodes" () (ELit (LInt 262144)))
(DData Private "SelfRef" () ((variant "SelfBind" (ConPos (TyCon "String"))) (variant "SelfEntry" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Private "Target" () ((variant "Target" (ConNamed (field "tgName" (TyCon "String")) (field "tgSelf" (TyCon "SelfRef")) (field "tgClauses" (TyApp (TyCon "List") (TyCon "CClause"))) (field "tgArity" (TyCon "Int")) (field "tgStatic" (TyApp (TyCon "List") (TyCon "Int"))) (field "tgFloated" (TyApp (TyCon "List") (TyCon "CBind")))))) ())
(DTypeSig false "targetTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyCon "Target"))))))
(DFunDef false "targetTable" ((PVar "noInline") (PVar "binds") (PVar "impls")) (EBlock (DoLet false false (PVar "denied") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoLet false false (PVar "fromBinds") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "denied")) (EVar "acc") (EApp (EApp (EApp (EApp (EApp (EVar "addTarget") (ELit (LString ""))) (EVar "name")) (EApp (EVar "SelfBind") (EVar "name"))) (EVar "clauses")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "row"))) (EMatch (EVar "row") (arm (PCons (PVar "first") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "addTarget") (ELit (LString ""))) (EVar "key")) (EApp (EApp (EVar "SelfEntry") (EApp (EVar "entryMethod") (EVar "first"))) (EApp (EVar "entryKey") (EVar "first")))) (EApp (EApp (EVar "map") (EVar "entryClause")) (EVar "row"))) (EVar "acc"))) (arm (PList) () (EVar "acc"))))) (EVar "fromBinds")) (EApp (EVar "entryRows") (EVar "impls"))))))
(DTypeSig false "addTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyApp (TyCon "OrdMap") (TyCon "Target"))))))))
(DFunDef false "addTarget" ((PVar "salt") (PVar "key") (PVar "self") (PVar "clauses") (PVar "acc")) (EMatch (EApp (EVar "sharedArity") (EVar "clauses")) (arm (PCon "Some" (PVar "arity")) () (EBlock (DoLet false false (PVar "size") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses"))) (DoLet false false (PVar "static") (EIf (EBinOp "||" (EBinOp ">" (EVar "size") (EVar "maxCopyBody")) (EApp (EApp (EVar "any") (EVar "dictClause")) (EVar "clauses"))) (EListLit) (EApp (EApp (EVar "filter") (EApp (EApp (EApp (EVar "staticAt") (EVar "self")) (EVar "arity")) (EVar "clauses"))) (ERangeList (ELit (LInt 0)) (EVar "arity") false)))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "static")) (EVar "acc") (EBlock (DoLet false false (PTuple (PVar "floatedClauses") (PVar "floated")) (EApp (EApp (EVar "floatClosed") (EBinOp "++" (EVar "key") (EVar "salt"))) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ERecordCreate "Target" ((fa "tgName" (EVar "key")) (fa "tgSelf" (EVar "self")) (fa "tgClauses" (EVar "floatedClauses")) (fa "tgArity" (EVar "arity")) (fa "tgStatic" (EVar "static")) (fa "tgFloated" (EVar "floated"))))) (EVar "acc")))))))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "floatClosed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyTuple (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "CBind"))))))
(DFunDef false "floatClosed" ((PVar "key") (PVar "clauses")) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 8))) (EApp (EVar "sha256Hex") (EVar "key")))) (DoLet false false (PVar "floated") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "out") (EApp (EApp (EVar "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EVar "floatGroup") (EVar "tag")) (EVar "floated"))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))) (EVar "clauses"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "reverse") (EUnOp "!" (EVar "floated")))))))
(DTypeSig false "floatGroup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "CBind"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "floatGroup" ((PVar "tag") (PVar "floated") (PVar "scope") (PAs "e" (PCon "CLetGroup" (PVar "binds") PWild))) (EBlock (DoLet false false (PVar "siblings") (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds"))) (DoLet false false (PVar "moving") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filter") (EApp (EApp (EVar "closedMember") (EVar "scope")) (EVar "siblings"))) (EVar "binds")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "moving")) (EVar "e") (EBlock (DoLet false true (PVar "floatName") (ELam ((PVar "x")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$f"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (EVar "floatName")) (EVar "moving"))) (DoExpr (EMatch (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EIf (EApp (EApp (EVar "elem") (EVar "x")) (EVar "moving")) (EApp (EVar "Some") (EApp (EVar "floatName") (EVar "x"))) (EVar "None")))) (EVar "e")) (arm (PCon "CLetGroup" (PVar "binds2") (PVar "body2")) () (EBlock (DoLet false false (PTuple (PVar "out") (PVar "stay")) (EApp (EApp (EVar "partition") (ELam ((PVar "b")) (EApp (EApp (EVar "elem") (EApp (EVar "bindName") (EVar "b"))) (EVar "names")))) (EVar "binds2"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "floated")) (EBinOp "++" (EApp (EVar "reverse") (EVar "out")) (EUnOp "!" (EVar "floated"))))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "stay")) (EVar "body2") (EApp (EApp (EVar "CLetGroup") (EVar "stay")) (EVar "body2")))))) (arm (PVar "other") () (EVar "other")))))))))
(DFunDef false "floatGroup" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "closedMember" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "closedMember" ((PVar "scope") (PVar "siblings") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "all") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "x")) (EBinOp "||" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "siblings"))))))) (EApp (EApp (EVar "freeNames") (EVar "params")) (EVar "body"))) (EApp (EVar "not") (EApp (EApp (EVar "readsDictionaryBesides") (EVar "params")) (EVar "body")))))))) (EVar "clauses")))
(DTypeSig false "readsDictionaryBesides" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readsDictionaryBesides" ((PVar "params") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EMatch (EVar "e") (arm (PCon "CMethod" PWild (PVar "ev")) () (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EVar "params"))))) (EApp (EVar "givenNames") (EVar "r"))))) (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext"))))) (arm (PCon "CDict" PWild (PVar "routes")) () (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EVar "params"))))) (EApp (EVar "givenNames") (EVar "r"))))) (EVar "routes"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "body")))
(DTypeSig false "dictClause" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "dictClause" ((PCon "CClause" (PVar "pats") PWild)) (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))
(DTypeSig false "sharedArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "sharedArity" ((PCons (PCon "CClause" (PVar "pats") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "length") (EVar "pats"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "clauseArity") (EVar "c")) (EVar "arity")))) (EVar "rest"))) (EApp (EVar "Some") (EVar "arity")) (EVar "None")))))
(DFunDef false "sharedArity" ((PList)) (EVar "None"))
(DTypeSig false "clauseArity" (TyFun (TyCon "CClause") (TyCon "Int")))
(DFunDef false "clauseArity" ((PCon "CClause" (PVar "pats") PWild)) (EApp (EVar "length") (EVar "pats")))
(DTypeSig false "entryRows" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "entryRows" ((PVar "impls")) (EBlock (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "rowKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "ent") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EVar "impls"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "grouped"))))))) (EApp (EVar "omKeys") (EVar "grouped"))))))
(DTypeSig false "rowKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rowKey" ((PVar "method") (PVar "word")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$row")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "word")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig false "staticAt" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "staticAt" ((PVar "self") (PVar "arity") (PVar "clauses") (PVar "p")) (EBinOp "&&" (EApp (EApp (EVar "any") (EApp (EVar "readsParam") (EVar "p"))) (EVar "clauses")) (EApp (EApp (EApp (EApp (EVar "staticByAudit") (EVar "self")) (EVar "arity")) (EVar "clauses")) (EVar "p"))))
(DTypeSig false "readsParam" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "readsParam" ((PVar "p") (PCon "CClause" (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "get") (EVar "p")) (EVar "pats")) (arm (PCon "Some" (PCon "PVar" (PVar "v") PWild PWild)) () (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "isVarNamed") (EVar "v")) (EVar "e"))))) (EVar "False")) (EVar "body"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isVarNamed" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isVarNamed" ((PVar "v") (PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "v")))
(DFunDef false "isVarNamed" (PWild PWild) (EVar "False"))
(DTypeSig false "staticByAudit" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "staticByAudit" ((PVar "self") (PVar "arity") (PVar "clauses") (PVar "p")) (EBlock (DoLet false false (PVar "audits") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "clauseAudit") (EVar "self")) (EVar "arity")) (EVar "p"))) (EVar "clauses"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "auOk"))) (EVar "audits")) (EApp (EApp (EVar "any") (ELam ((PVar "a")) (EBinOp "&&" (EFieldAccess (EVar "a") "auApplied") (EBinOp "||" (EFieldAccess (EVar "a") "auRecursive") (EFieldAccess (EVar "a") "auLocal"))))) (EVar "audits"))))))
(DData Private "Audit" () ((variant "Audit" (ConNamed (field "auOk" (TyCon "Bool")) (field "auRecursive" (TyCon "Bool")) (field "auApplied" (TyCon "Bool")) (field "auLocal" (TyCon "Bool"))))) ())
(DTypeSig false "clauseAudit" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Audit"))))))
(DFunDef false "clauseAudit" ((PVar "self") (PVar "arity") (PVar "p") (PCon "CClause" (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "get") (EVar "p")) (EVar "pats")) (arm (PCon "Some" (PCon "PVar" (PVar "v") PWild PWild)) () (EBlock (DoLet false false (PVar "counts") (EApp (EVar "Ref") (ERecordCreate "Counts" ((fa "reads" (ELit (LInt 0))) (fa "heads" (ELit (LInt 0))) (fa "passes" (ELit (LInt 0))) (fa "selfRefs" (ELit (LInt 0))) (fa "selfCalls" (ELit (LInt 0))) (fa "bad" (EVar "False")))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EApp (EVar "countSite") (EVar "self")) (EVar "arity")) (EVar "p")) (EVar "v")) (EVar "counts"))) (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "removeAt") (EVar "p")) (EVar "pats"))) (EVar "omEmpty"))) (EVar "body"))) (DoLet false false (PVar "c") (EUnOp "!" (EVar "counts"))) (DoExpr (ERecordCreate "Audit" ((fa "auOk" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "c") "bad")) (EBinOp "==" (EFieldAccess (EVar "c") "reads") (EBinOp "+" (EFieldAccess (EVar "c") "heads") (EFieldAccess (EVar "c") "passes")))) (EBinOp "==" (EFieldAccess (EVar "c") "selfRefs") (EFieldAccess (EVar "c") "selfCalls")))) (fa "auRecursive" (EBinOp ">" (EFieldAccess (EVar "c") "selfCalls") (ELit (LInt 0)))) (fa "auApplied" (EBinOp ">" (EFieldAccess (EVar "c") "heads") (ELit (LInt 0)))) (fa "auLocal" (EApp (EApp (EVar "appliedLocally") (EVar "v")) (EVar "body")))))))) (arm (PCon "Some" (PCon "PWild")) () (EBlock (DoLet false false (PVar "refs") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "e")) (EBlock (DoExpr (EIf (EApp (EApp (EApp (EVar "isSelfRef") (EVar "self")) (EVar "scope")) (EVar "e")) (EApp (EApp (EVar "$setRef") (EVar "refs")) (EBinOp "+" (EUnOp "!" (EVar "refs")) (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EVar "e"))))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (ERecordCreate "Audit" ((fa "auOk" (EBinOp "==" (EUnOp "!" (EVar "refs")) (ELit (LInt 0)))) (fa "auRecursive" (EVar "False")) (fa "auApplied" (EVar "False")) (fa "auLocal" (EVar "False"))))))) (arm PWild () (ERecordCreate "Audit" ((fa "auOk" (EVar "False")) (fa "auRecursive" (EVar "False")) (fa "auApplied" (EVar "False")) (fa "auLocal" (EVar "False")))))))
(DTypeSig false "appliedLocally" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "appliedLocally" ((PVar "v") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EMatch (EVar "e") (arm (PCon "CLetGroup" (PVar "binds") PWild) () (EApp (EApp (EVar "any") (EApp (EVar "bindApplies") (EVar "v"))) (EVar "binds"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "body")))
(DTypeSig false "bindApplies" (TyFun (TyCon "String") (TyFun (TyCon "CBind") (TyCon "Bool"))))
(DFunDef false "bindApplies" ((PVar "v") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "any") (ELam ((PCon "CClause" PWild (PVar "b"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EMatch (EVar "e") (arm (PCon "CApp" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EBinOp "==" (EVar "x") (EVar "v"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "b")))) (EVar "clauses")))
(DData Private "Counts" () ((variant "Counts" (ConNamed (field "reads" (TyCon "Int")) (field "heads" (TyCon "Int")) (field "passes" (TyCon "Int")) (field "selfRefs" (TyCon "Int")) (field "selfCalls" (TyCon "Int")) (field "bad" (TyCon "Bool"))))) ())
(DTypeSig false "countSite" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "Counts")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))))
(DFunDef false "countSite" ((PVar "self") (PVar "arity") (PVar "p") (PVar "v") (PVar "counts") (PVar "scope") (PVar "e")) (EBlock (DoLet false false (PVar "c") (EUnOp "!" (EVar "counts"))) (DoLet false false (PVar "visible") (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "v")) (EVar "scope")))) (DoLet false false (PVar "next") (EMatch (EVar "e") (arm (PCon "CVar" (PVar "x") PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "v")) (EVar "visible")))) (ERecordUpdate (EVar "c") ((fa "reads" (EBinOp "+" (EFieldAccess (EVar "c") "reads") (ELit (LInt 1))))))) (arm (PCon "CApp" (PCon "CVar" (PVar "x") PWild) PWild PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "v")) (EVar "visible")))) (ERecordUpdate (EVar "c") ((fa "heads" (EBinOp "+" (EFieldAccess (EVar "c") "heads") (ELit (LInt 1))))))) (arm (PCon "CApp" (PVar "head") (PVar "args") PWild) ((GBool (EApp (EApp (EApp (EVar "isSelfRef") (EVar "self")) (EVar "scope")) (EVar "head")))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "args")) (EVar "arity")) (EApp (EApp (EApp (EVar "passesOn") (EVar "v")) (EVar "visible")) (EApp (EApp (EVar "get") (EVar "p")) (EVar "args")))) (ERecordUpdate (EVar "c") ((fa "passes" (EBinOp "+" (EFieldAccess (EVar "c") "passes") (ELit (LInt 1)))) (fa "selfCalls" (EBinOp "+" (EFieldAccess (EVar "c") "selfCalls") (ELit (LInt 1)))))) (ERecordUpdate (EVar "c") ((fa "bad" (EVar "True")))))) (arm PWild () (EVar "c")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counts")) (EIf (EApp (EApp (EApp (EVar "isSelfRef") (EVar "self")) (EVar "scope")) (EVar "e")) (ERecordUpdate (EVar "next") ((fa "selfRefs" (EBinOp "+" (EFieldAccess (EVar "next") "selfRefs") (ELit (LInt 1)))))) (EVar "next")))) (DoExpr (EVar "e"))))
(DTypeSig false "passesOn" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "passesOn" ((PVar "v") (PVar "visible") (PCon "Some" (PCon "CVar" (PVar "x") PWild))) (EBinOp "&&" (EVar "visible") (EBinOp "==" (EVar "x") (EVar "v"))))
(DFunDef false "passesOn" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "isSelfRef" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isSelfRef" ((PCon "SelfBind" (PVar "name")) (PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))))
(DFunDef false "isSelfRef" ((PCon "SelfEntry" (PVar "method") (PVar "word")) PWild (PCon "CMethod" (PVar "m") (PVar "ev"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "m") (EVar "method")) (EApp (EVar "closedEvidence") (EVar "ev"))) (EBinOp "==" (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "Some") (EVar "word")))))
(DFunDef false "isSelfRef" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "closedEvidence" (TyFun (TyCon "MethodEvidence") (TyCon "Bool")))
(DFunDef false "closedEvidence" ((PVar "ev")) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" PWild PWild PWild) () (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "ev") "mePrereqs")) (EApp (EVar "isEmpty") (EFieldAccess (EVar "ev") "meContext")))) (arm PWild () (EVar "False"))))
(DData Private "ArgFacts" () ((variant "ArgFacts" (ConNamed (field "afArities" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "afWork" (TyCon "OccurrenceWork"))))) ())
(DTypeSig false "arityTable" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "arityTable" ((PVar "binds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "length") (EVar "pats"))) (EVar "acc"))) (arm (PList) () (EVar "acc"))))) (EVar "omEmpty")) (EVar "binds")))
(DData Private "Made" () ((variant "Made" (ConNamed (field "workers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "byKey" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "copied" (TyCon "Int")) (field "copiedFrom" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "sources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "caller" (TyCon "String")) (field "site" (TyCon "String")) (field "callers" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tag" (TyCon "String"))))) ())
(DData Private "Value" () ((variant "Value" (ConNamed (field "vaTemplate" (TyCon "CExpr")) (field "vaFree" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))))) ())
(DTypeSig false "rewriteBind" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Made")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "CBind")))))))
(DFunDef false "rewriteBind" ((PVar "table") (PVar "known") (PVar "made") (PVar "facts") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "made")) (ERecordUpdate (EUnOp "!" (EVar "made")) ((fa "caller" (EVar "name")) (fa "site" (EVar "name")))))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "binderIds") (EVar "facts")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EListLit (EVar "b"))) (EListLit)) (EListLit)) (EListLit)) (EListLit)) (EVar "facts")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EVar "rewriteSite") (EVar "table")) (EVar "known")) (EVar "made")) (EVar "ids"))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))))
(DTypeSig false "rewriteEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Made")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))))))
(DFunDef false "rewriteEntry" ((PVar "table") (PVar "known") (PVar "made") (PVar "facts") (PVar "ent")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "made")) (ERecordUpdate (EUnOp "!" (EVar "made")) ((fa "caller" (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "ent"))) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "moduleOwner") (EVar "mid"))) (arm (PCon "None") () (ELit (LString ""))))) (fa "site" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "entryKey") (EVar "ent"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "ent")))) (ELit (LString "")))))))) (DoLet false false (PVar "alone") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EListLit)) (EListLit)) (EListLit)) (EListLit (EVar "ent"))) (EListLit)) (EVar "facts"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "binderIds") (EVar "facts")) (EVar "alone"))) (DoExpr (EMatch (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EApp (EApp (EVar "rewriteSite") (EVar "table")) (EVar "known")) (EVar "made")) (EVar "ids"))) (EVar "alone")) (arm (PCon "CProgram" PWild PWild PWild (PList (PVar "out")) PWild PWild) () (EVar "out")) (arm PWild () (EVar "ent"))))))
(DTypeSig false "binderIds" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))))))
(DFunDef false "binderIds" (PWild (PVar "prog")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false PWild (EApp (EApp (EVar "mapProgramBinders") (ELam ((PVar "site") (PVar "x") (PVar "bid")) (EBlock (DoExpr (EMatch (EVar "site") (arm (PCon "PatternBinder" PWild) () (EApp (EApp (EVar "$setRef") (EVar "seen")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EVar "seen"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "Some") (EVar "bid"))) (EUnOp "!" (EVar "seen")))) (arm (PCon "Some" (PCon "Some" (PVar "old"))) ((GBool (EBinOp "==" (EVar "old") (EVar "bid")))) (EUnOp "!" (EVar "seen"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "None")) (EUnOp "!" (EVar "seen"))))))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "bid"))))) (EVar "prog"))) (DoExpr (EUnOp "!" (EVar "seen")))))
(DTypeSig false "rewriteSite" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Made")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "rewriteSite" ((PVar "table") (PVar "known") (PVar "made") (PVar "ids") (PVar "scope") (PAs "e" (PCon "CApp" (PVar "head") (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EApp (EVar "targetAt") (EVar "table")) (EVar "scope")) (EVar "head")) (arm (PCon "Some" (PVar "tgt")) ((GBool (EBinOp "==" (EApp (EVar "length") (EVar "args")) (EFieldAccess (EVar "tgt") "tgArity")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "firstValue") (EVar "known")) (EVar "ids")) (EVar "scope")) (EVar "args")) (EFieldAccess (EVar "tgt") "tgStatic")) (arm (PCon "Some" (PTuple PWild (PVar "value"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "args")) (ELit (LInt 1))) (EApp (EVar "isEmpty") (EFieldAccess (EVar "value") "vaFree"))))) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "p") (PVar "value"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "workerFor") (EVar "made")) (EVar "tgt")) (EVar "p")) (EVar "value")) (arm (PCon "Some" (PVar "worker")) () (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "worker")) (EVar "AGlobal"))) (EBinOp "++" (EApp (EApp (EVar "removeAt") (EVar "p")) (EVar "args")) (EApp (EApp (EVar "map") (ELam ((PVar "fv")) (EApp (EApp (EVar "CVar") (EApp (EVar "fst") (EVar "fv"))) (EVar "AGlobal")))) (EFieldAccess (EVar "value") "vaFree")))) (EVar "site"))) (arm (PCon "None") () (EVar "e")))) (arm (PCon "None") () (EVar "e")))) (arm PWild () (EVar "e"))))
(DFunDef false "rewriteSite" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "targetAt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Target"))))))
(DFunDef false "targetAt" ((PVar "table") (PVar "scope") (PCon "CVar" (PVar "f") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "table"))))
(DFunDef false "targetAt" ((PVar "table") PWild (PCon "CMethod" (PVar "m") (PVar "ev"))) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" (PVar "word") PWild PWild) ((GBool (EApp (EVar "closedEvidence") (EVar "ev")))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "rowKey") (EVar "m")) (EVar "word"))) (EVar "table"))) (arm PWild () (EVar "None"))))
(DFunDef false "targetAt" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "firstValue" (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Value")))))))))
(DFunDef false "firstValue" ((PVar "known") (PVar "ids") (PVar "scope") (PVar "args") (PVar "positions")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EApp (EVar "get") (EVar "p")) (EVar "args")) (arm (PCon "Some" (PVar "arg")) () (EMatch (EApp (EApp (EApp (EApp (EVar "knownValue") (EVar "known")) (EVar "ids")) (EVar "scope")) (EVar "arg")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Some") (ETuple (EVar "p") (EVar "value")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))) (clause ((PList)) (EVar "None")))) (EApp (EVar "go") (EVar "positions"))))
(DTypeSig false "knownValue" (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Value")))))))
(DFunDef false "knownValue" (PWild (PVar "ids") (PVar "scope") (PAs "lam" (PCon "CLam" PWild PWild))) (EIf (EApp (EVar "readsGivenOrAssigns") (EVar "lam")) (EVar "None") (EApp (EApp (EApp (EVar "closeOver") (EVar "ids")) (EVar "scope")) (EVar "lam"))))
(DFunDef false "knownValue" ((PVar "known") PWild (PVar "scope") (PAs "e" (PCon "CVar" (PVar "f") PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EVar "None") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "known") "afArities")) (arm (PCon "Some" (PVar "arity")) ((GBool (EBinOp ">" (EVar "arity") (ELit (LInt 0))))) (EApp (EVar "Some") (ERecordCreate "Value" ((fa "vaTemplate" (EVar "e")) (fa "vaFree" (EListLit)))))) (arm PWild () (EVar "None")))))
(DFunDef false "knownValue" ((PVar "known") (PVar "ids") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "partial") PWild))) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EApp (EVar "not") (EApp (EApp (EVar "all") (EVar "isAtom")) (EVar "partial")))) (EVar "None") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "known") "afArities")) (arm (PCon "Some" (PVar "arity")) ((GBool (EBinOp ">" (EVar "arity") (EApp (EVar "length") (EVar "partial"))))) (EApp (EApp (EApp (EVar "closeOver") (EVar "ids")) (EVar "scope")) (EVar "e"))) (arm PWild () (EVar "None")))))
(DFunDef false "knownValue" ((PVar "known") PWild PWild (PAs "e" (PCon "CMethod" PWild (PVar "ev")))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "closedEvidence") (EVar "ev")) (EBinOp ">" (EFieldAccess (EVar "ev") "meArity") (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EVar "occurrenceRuns") (EFieldAccess (EVar "known") "afWork")) (EVar "e")))) (EApp (EVar "Some") (ERecordCreate "Value" ((fa "vaTemplate" (EVar "e")) (fa "vaFree" (EListLit))))) (EVar "None")))
(DFunDef false "knownValue" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "isAtom" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isAtom" ((PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isAtom" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isAtom" (PWild) (EVar "False"))
(DTypeSig false "readsGivenOrAssigns" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "readsGivenOrAssigns" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "givenOrAssign") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "givenOrAssign" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "givenOrAssign" ((PCon "CMethod" PWild (PVar "ev"))) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "givenNames") (EFieldAccess (EVar "ev") "meDispatch")))) (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "givenNames") (EVar "r")))))) (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))))
(DFunDef false "givenOrAssign" ((PCon "CDict" PWild (PVar "routes"))) (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "givenNames") (EVar "r")))))) (EVar "routes")))
(DFunDef false "givenOrAssign" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EVar "isAssign")) (EVar "stmts")))
(DFunDef false "givenOrAssign" (PWild) (EVar "False"))
(DTypeSig false "isAssign" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "isAssign" ((PCon "CSAssign" PWild PWild)) (EVar "True"))
(DFunDef false "isAssign" (PWild) (EVar "False"))
(DTypeSig false "closeOver" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Value"))))))
(DFunDef false "closeOver" ((PVar "ids") (PVar "scope") (PVar "e")) (ELet false (PVar "locals") (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "dedup") (EApp (EVar "reverse") (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "e"))))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "readsLocalDict") (EVar "locals")) (EVar "e")) (EVar "None") (EApp (EApp (EVar "traverse") (EApp (EVar "localId") (EVar "ids"))) (EVar "locals")))) (ELam ((PVar "free")) (ELet false (PVar "renames") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PTuple (PVar "x") PWild))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "freeParam") (EVar "i"))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "indexed") (EVar "free"))) (EApp (EVar "Some") (ERecordCreate "Value" ((fa "vaTemplate" (EApp (EApp (EVar "renameFree") (EVar "renames")) (EVar "e"))) (fa "vaFree" (EVar "free"))))))))))
(DTypeSig false "readsLocalDict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readsLocalDict" ((PVar "locals") (PVar "e")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EVar "locals")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "dictOf") (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))))
(DTypeSig false "dictOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "dictOf" ((PVar "names") (PCon "CDict" (PVar "f") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "names")))
(DFunDef false "dictOf" (PWild PWild) (EVar "False"))
(DTypeSig false "localId" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "BinderId"))))))
(DFunDef false "localId" ((PVar "ids") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "ids")) (arm (PCon "Some" (PCon "Some" (PVar "bid"))) () (EApp (EVar "Some") (ETuple (EVar "x") (EVar "bid")))) (arm PWild () (EVar "None"))))
(DTypeSig false "freeParam" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "freeParam" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$sa")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "renameFree" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "renameFree" ((PVar "renames") (PVar "e")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "n")) (EMatch (EVar "n") (arm (PCon "CVar" (PVar "x") (PVar "addr")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EApp (EApp (EVar "CVar") (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "renames")))) (EVar "addr"))) (arm PWild () (EVar "n"))))) (EVar "omEmpty")) (EVar "e")))
(DTypeSig false "workerFor" (TyFun (TyApp (TyCon "Ref") (TyCon "Made")) (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "workerFor" ((PVar "made") (PVar "tgt") (PVar "p") (PVar "value")) (EBlock (DoLet false false (PVar "m") (EUnOp "!" (EVar "made"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "copyKey") (EVar "tgt")) (EVar "p")) (EVar "value"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "m") "byKey")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "Some") (EVar "name"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "freeName") (EVar "tgt")) (EFieldAccess (EVar "m") "sources")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "siteKey") (EVar "tgt")) (EVar "p")) (EVar "value")) (EFieldAccess (EVar "m") "site")) (EFieldAccess (EVar "m") "tag")))) (DoLet false false (PVar "tag") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 8))) (ELit (LInt 24))) (EVar "name"))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "localsApart") (EVar "tag")) (EApp (EApp (EApp (EApp (EApp (EVar "copyClause") (EVar "tgt")) (EVar "p")) (EVar "value")) (EVar "name")) (EVar "c"))))) (EFieldAccess (EVar "tgt") "tgClauses"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (DoLet false false (PVar "size") (EApp (EVar "workerSize") (EVar "worker"))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EFieldAccess (EVar "m") "copied") (EVar "size")) (EVar "maxCopiedNodes")) (EVar "None") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "made")) (ERecordUpdate (EVar "m") ((fa "workers" (EBinOp "::" (EVar "worker") (EFieldAccess (EVar "m") "workers"))) (fa "copiedFrom" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "tgt") "tgName")) (ELit LUnit)) (EFieldAccess (EVar "m") "copiedFrom"))) (fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EFieldAccess (EVar "tgt") "tgName")) (EFieldAccess (EVar "m") "sources"))) (fa "callers" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EFieldAccess (EVar "m") "caller")) (EFieldAccess (EVar "m") "callers"))) (fa "byKey" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "name")) (EFieldAccess (EVar "m") "byKey"))) (fa "copied" (EBinOp "+" (EFieldAccess (EVar "m") "copied") (EVar "size"))))))) (DoExpr (EApp (EVar "Some") (EVar "name"))))))))))))
(DTypeSig false "freeName" (TyFun (TyCon "Target") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "freeName" ((PVar "tgt") (PVar "sources") (PVar "key")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "copyName") (EVar "tgt")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (EVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "sources")) (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "name"))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "copyName" (TyFun (TyCon "Target") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "copyName" ((PVar "tgt") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "copyPrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 16))) (EApp (EVar "sha256Hex") (EVar "key"))))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EApp (EVar "selfLabel") (EFieldAccess (EVar "tgt") "tgSelf")))) (ELit (LString ""))))
(DTypeSig false "copyPrefix" (TyCon "String"))
(DFunDef false "copyPrefix" () (ELit (LString "$static$")))
(DTypeSig false "selfLabel" (TyFun (TyCon "SelfRef") (TyCon "String")))
(DFunDef false "selfLabel" ((PCon "SelfBind" (PVar "name"))) (EVar "name"))
(DFunDef false "selfLabel" ((PCon "SelfEntry" (PVar "method") PWild)) (EVar "method"))
(DTypeSig false "valueSexp" (TyFun (TyCon "Value") (TyCon "String")))
(DFunDef false "valueSexp" ((PVar "value")) (EApp (EApp (EVar "cexprSexp") (EVar "faithfulSexpMode")) (EFieldAccess (EVar "value") "vaTemplate")))
(DTypeSig false "valuePlaces" (TyFun (TyCon "Value") (TyCon "String")))
(DFunDef false "valuePlaces" ((PVar "value")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "++" (EApp (EVar "raisePlaces") (EVar "e")) (EVar "acc")))) (EListLit)) (EFieldAccess (EVar "value") "vaTemplate"))))
(DTypeSig false "raisePlaces" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "raisePlaces" ((PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") (PVar "site"))) (EIf (EBinOp "||" (EApp (EApp (EVar "elem") (EVar "op")) (EListLit (ELit (LString "/")) (ELit (LString "%")))) (EApp (EApp (EVar "checksOverflow") (EVar "op")) (EVar "tag"))) (EListLit (EApp (EVar "placeKey") (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "raisePlaces" ((PCon "CUnOp" (PVar "op") PWild (PVar "tag") (PVar "site"))) (EIf (EApp (EApp (EVar "checksOverflow") (EVar "op")) (EVar "tag")) (EListLit (EApp (EVar "placeKey") (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "raisePlaces" ((PCon "CApp" (PCon "CVar" (PVar "name") PWild) PWild (PAs "call" (PCon "CallSite" PWild PWild (PVar "site"))))) (EIf (EBinOp "&&" (EApp (EVar "isSited") (EVar "call")) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "abortingExterns"))) (EListLit (EApp (EVar "placeKey") (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "raisePlaces" ((PCon "CLetGroup" (PVar "binds") PWild)) (EApp (EApp (EVar "map") (EVar "bindPlace")) (EVar "binds")))
(DFunDef false "raisePlaces" ((PCon "CDecision" PWild PWild (PVar "tree"))) (EApp (EVar "missPlace") (EVar "tree")))
(DFunDef false "raisePlaces" (PWild) (EListLit))
(DTypeSig false "checksOverflow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "checksOverflow" ((PVar "op") (PVar "tag")) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")))) (EApp (EApp (EVar "elem") (EVar "tag")) (EListLit (ELit (LString "")) (ELit (LString "Int"))))))
(DTypeSig false "bindPlace" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindPlace" ((PCon "CBind" PWild PWild (PVar "site") PWild)) (EApp (EVar "placeKey") (EVar "site")))
(DTypeSig false "missPlace" (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "missPlace" ((PCon "CTFail" (PCon "NoArm" (PVar "site")))) (EListLit (EApp (EVar "placeKey") (EVar "site"))))
(DFunDef false "missPlace" ((PCon "CTFail" (PCon "LetRefuted" (PVar "site")))) (EListLit (EApp (EVar "placeKey") (EVar "site"))))
(DFunDef false "missPlace" ((PCon "CTFail" (PCon "VariantMiss" (PVar "site") PWild))) (EListLit (EApp (EVar "placeKey") (EVar "site"))))
(DFunDef false "missPlace" ((PCon "CTLeaf" PWild)) (EListLit))
(DFunDef false "missPlace" ((PCon "CTGuard" PWild (PVar "onFail"))) (EApp (EVar "missPlace") (EVar "onFail")))
(DFunDef false "missPlace" ((PCon "CTDrop" (PVar "rest"))) (EApp (EVar "missPlace") (EVar "rest")))
(DFunDef false "missPlace" ((PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EMatch (EApp (EVar "missPlace") (EVar "fallback")) (arm (PList) () (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "flatMap") (EVar "branchPlace")) (EVar "branches")))) (arm (PVar "place") () (EVar "place"))))
(DTypeSig false "branchPlace" (TyFun (TyCon "CTBranch") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "branchPlace" ((PCon "CTBranch" PWild (PVar "tree"))) (EApp (EVar "missPlace") (EVar "tree")))
(DTypeSig false "placeKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "placeKey" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "column") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "file")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "column")))) (ELit (LString ""))))
(DTypeSig false "copyKey" (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyCon "String")))))
(DFunDef false "copyKey" ((PVar "tgt") (PVar "p") (PVar "value")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EVar "map") (ELam ((PVar "fv")) (EApp (EVar "bidKey") (EApp (EVar "snd") (EVar "fv"))))) (EFieldAccess (EVar "value") "vaFree")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EFieldAccess (EVar "tgt") "tgName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "p")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "ids"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "valueSexp") (EVar "value")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "valuePlaces") (EVar "value")))) (ELit (LString ""))))))
(DTypeSig false "siteKey" (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "siteKey" ((PVar "tgt") (PVar "p") (PVar "value") (PVar "site")) (EMatch (EFieldAccess (EVar "value") "vaFree") (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EFieldAccess (EVar "tgt") "tgName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "p")))) (ELit (LString "||"))) (EApp (EVar "$core.display") (EApp (EVar "valueSexp") (EVar "value")))) (ELit (LString "")))) (arm (PVar "free") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "fv")) (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "fv"))))) (EVar "free")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EFieldAccess (EVar "tgt") "tgName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "p")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "site")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "valueSexp") (EVar "value")))) (ELit (LString ""))))))))
(DTypeSig false "bidKey" (TyFun (TyCon "BinderId") (TyCon "String")))
(DFunDef false "bidKey" ((PCon "BinderId" (PVar "file") (PVar "n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "file")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))
(DTypeSig false "workerSize" (TyFun (TyCon "CBind") (TyCon "Int")))
(DFunDef false "workerSize" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses")))
(DTypeSig false "copyClause" (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyCon "CClause")))))))
(DFunDef false "copyClause" ((PVar "tgt") (PVar "p") (PVar "value") (PVar "worker") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "extra") (EApp (EApp (EVar "map") (ELam ((PVar "iv")) (EMatch (EVar "iv") (arm (PTuple (PVar "i") (PTuple PWild (PVar "bid"))) () (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "freeParam") (EVar "i"))) (EVar "noDeclLoc")) (EVar "bid")))))) (EApp (EVar "indexed") (EFieldAccess (EVar "value") "vaFree")))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "removeAt") (EVar "p")) (EVar "pats"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "p")) (EVar "pats")) (arm (PCon "Some" (PCon "PVar" (PVar "v") PWild PWild)) () (EBlock (DoLet false false (PVar "copies") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "kept") (EVar "extra"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "copySite") (EVar "tgt")) (EVar "p")) (EVar "value")) (EVar "worker")) (EVar "v")) (EVar "copies"))) (EApp (EApp (EVar "bindPats") (EBinOp "++" (EVar "kept") (EVar "extra"))) (EVar "omEmpty"))) (EVar "body")))))) (arm PWild () (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "kept") (EVar "extra"))) (EVar "body")))))))
(DTypeSig false "localsApart" (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "localsApart" ((PVar "tag") (PAs "clause" (PCon "CClause" (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "locals") (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EMatch (EVar "e") (arm (PCon "CLetGroup" (PVar "binds") PWild) () (EBinOp "++" (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EListLit)) (EVar "body"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "locals")) (EVar "clause") (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EIf (EApp (EApp (EVar "elem") (EVar "x")) (EVar "locals")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "")))) (EVar "None")))) (EVar "body")))))))
(DTypeSig false "copySite" (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))))
(DFunDef false "copySite" (PWild PWild (PVar "value") PWild (PVar "v") (PVar "copies") (PVar "scope") (PCon "CApp" (PCon "CVar" (PVar "x") PWild) (PVar "args") (PVar "site"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "v")) (EVar "scope")))) (EApp (EApp (EApp (EVar "applied") (EApp (EApp (EVar "instance") (EVar "copies")) (EFieldAccess (EVar "value") "vaTemplate"))) (EVar "args")) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "copySite" ((PVar "tgt") (PVar "p") (PVar "value") (PVar "worker") PWild PWild (PVar "scope") (PCon "CApp" (PVar "head") (PVar "args") (PVar "site"))) (EIf (EApp (EApp (EApp (EVar "isSelfRef") (EFieldAccess (EVar "tgt") "tgSelf")) (EVar "scope")) (EVar "head")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "worker")) (EVar "AGlobal"))) (EBinOp "++" (EApp (EApp (EVar "removeAt") (EVar "p")) (EVar "args")) (EApp (EApp (EVar "map") (ELam ((PVar "iv")) (EApp (EApp (EVar "CVar") (EApp (EVar "freeParam") (EApp (EVar "fst") (EVar "iv")))) (EVar "AGlobal")))) (EApp (EVar "indexed") (EFieldAccess (EVar "value") "vaFree"))))) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "copySite" (PWild PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "instance" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "instance" ((PVar "copies") (PAs "lam" (PCon "CLam" PWild PWild))) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "copies"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "copies")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$sa"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))) (EVar "lam")))))
(DFunDef false "instance" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "applied" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallSite") (TyCon "CExpr")))))
(DFunDef false "applied" ((PCon "CApp" (PVar "f") (PVar "partial") PWild) (PVar "args") (PVar "site")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "partial") (EVar "args"))) (EVar "site")))
(DFunDef false "applied" ((PVar "f") (PVar "args") (PVar "site")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "args")) (EVar "site")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" true) (mem "Loc" true) (mem "Pat" true) (mem "Route" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "BinderSite" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CImplEntry" false) (mem "CProgram" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "CallSite" true) (mem "DeclFacts" true) (mem "FailSite" true) (mem "LinkedRows" true) (mem "LinkedTables" true) (mem "MethodEvidence" true) (mem "unitTag" false) (mem "entryArityKey" false) (mem "entryKey" false) (mem "entryParts" false) (mem "entryMethod" false) (mem "implOwner" false) (mem "givenNames" false) (mem "instanceWord" false) (mem "leadingDictParams" false) (mem "linkedBody" false) (mem "linkedEntryBody" false) (mem "mapProgramBinders" false))))
(DUse false (UseGroup ("ir" "core_ir_sexp") ((mem "cexprSexp" false) (mem "faithfulSexpMode" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "abortingExterns" false) (mem "entryClause" false) (mem "isSited" false))))
(DUse false (UseGroup ("ir" "occurrence_work") ((mem "OccurrenceWork" false) (mem "occurrenceWork" false) (mem "occurrenceRuns" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "nodeCount" false) (mem "patBinders" false) (mem "renameBinders" false) (mem "rewriteExprScoped" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "indexed" false) (mem "partition" false) (mem "removeAt" false) (mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "joinWith" false) (mem "lenKey" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true) (mem "moduleOwner" false))))
(DTypeSig true "specializeStaticArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "specializeStaticArgs" ((PVar "noInline") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "made") (EApp (EVar "Ref") (ERecordCreate "Made" ((fa "workers" (EListLit)) (fa "byKey" (EVar "omEmpty")) (fa "copied" (ELit (LInt 0))) (fa "copiedFrom" (EVar "omEmpty")) (fa "sources" (EVar "omEmpty")) (fa "caller" (ELit (LString ""))) (fa "site" (ELit (LString ""))) (fa "callers" (EVar "omEmpty")) (fa "tag" (EApp (EVar "unitTag") (EFieldAccess (EVar "facts") "factLinked"))))))) (DoLet false false (PVar "linked") (EFieldAccess (EVar "facts") "factLinked")) (DoLet false false (PVar "reads") (EApp (EApp (EVar "foreignReads") (EVar "binds")) (EVar "impls"))) (DoLet false false (PVar "table") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "foreignTarget") (EVar "linked"))) (EApp (EApp (EApp (EVar "targetTable") (EVar "noInline")) (EVar "binds")) (EVar "impls"))) (EVar "reads"))) (DoLet false false (PVar "known") (ERecordCreate "ArgFacts" ((fa "afArities" (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "foreignArity") (EVar "linked"))) (EApp (EVar "arityTable") (EVar "binds"))) (EVar "reads"))) (fa "afWork" (EApp (EVar "occurrenceWork") (EVar "prog")))))) (DoLet false false (PVar "rewritten") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "rewriteBind") (EVar "table")) (EVar "known")) (EVar "made")) (EVar "facts"))) (EVar "binds"))) (DoLet false false (PVar "entries") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "rewriteEntry") (EVar "table")) (EVar "known")) (EVar "made")) (EVar "facts"))) (EVar "impls"))) (DoLet false false (PVar "floated") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EListLit (EVar "key") (EVar "key"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EFieldAccess (EVar "t") "tgFloated"))) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "table"))))))) (EApp (EVar "omKeys") (EFieldAccess (EUnOp "!" (EVar "made")) "copiedFrom")))) (DoLet false false (PVar "copies") (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "w"))) (DoLet false false (PVar "source") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EUnOp "!" (EVar "made")) "sources")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EUnOp "!" (EVar "made")) "callers")) (arm (PCon "Some" (PVar "caller")) ((GBool (EBinOp "/=" (EVar "caller") (ELit (LString ""))))) (ETuple (EVar "w") (EListLit (EVar "source") (EVar "caller")))) (arm PWild () (ETuple (EVar "w") (EListLit (EVar "source"))))))))) (EApp (EVar "reverse") (EFieldAccess (EUnOp "!" (EVar "made")) "workers")))) (DoLet false false (PVar "workers") (EBinOp "++" (EVar "floated") (EVar "copies"))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "worker") (PVar "from"))) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "worker"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "static-argument-worker"))) (EBinOp "::" (EVar "name") (EVar "from")))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "workers"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "rewritten") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "workers")))) (EVar "ca")) (EVar "ct")) (EVar "entries")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))))))))
(DData Private "Read" () ((variant "ReadName" (ConPos (TyCon "String"))) (variant "ReadRow" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "foreignReads" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "Read")))))
(DFunDef false "foreignReads" ((PVar "binds") (PVar "impls")) (EBlock (DoLet false false (PVar "fromBinds") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "noteRead")) (EVar "inner")) (EVar "body")))) (EVar "acc")) (EVar "clauses")))) (EListLit)) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "ent")) (EApp (EApp (EApp (EVar "foldExpr") (EVar "noteRead")) (EVar "acc")) (EApp (EVar "snd") (EApp (EVar "entryParts") (EVar "ent")))))) (EVar "fromBinds")) (EVar "impls")))))
(DTypeSig false "noteRead" (TyFun (TyApp (TyCon "List") (TyCon "Read")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "Read")))))
(DFunDef false "noteRead" ((PVar "acc") (PCon "CVar" (PVar "f") PWild)) (EBinOp "::" (EApp (EVar "ReadName") (EVar "f")) (EVar "acc")))
(DFunDef false "noteRead" ((PVar "acc") (PCon "CMethod" (PVar "m") (PVar "ev"))) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" (PVar "word") PWild PWild) () (EBinOp "::" (EApp (EApp (EVar "ReadRow") (EVar "m")) (EVar "word")) (EVar "acc"))) (arm PWild () (EVar "acc"))))
(DFunDef false "noteRead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "foreignTarget" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyCon "Read") (TyApp (TyCon "OrdMap") (TyCon "Target"))))))
(DFunDef false "foreignTarget" ((PVar "linked") (PVar "table") (PCon "ReadName" (PVar "f"))) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "table")) (EApp (EApp (EVar "startsWith") (EVar "copyPrefix")) (EVar "f"))) (EVar "table") (EMatch (EApp (EApp (EVar "linkedBody") (EVar "linked")) (EVar "f")) (arm (PCon "Some" (PCon "CBind" PWild (PVar "clauses") PWild PWild)) () (EApp (EApp (EApp (EApp (EApp (EVar "addTarget") (EApp (EVar "unitTag") (EVar "linked"))) (EVar "f")) (EApp (EVar "SelfBind") (EVar "f"))) (EVar "clauses")) (EVar "table"))) (arm (PCon "None") () (EVar "table")))))
(DFunDef false "foreignTarget" ((PVar "linked") (PVar "table") (PCon "ReadRow" (PVar "m") (PVar "word"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "rowKey") (EVar "m")) (EVar "word"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "table")) (EVar "table") (EMatch (EApp (EApp (EVar "linkedEntryBody") (EVar "linked")) (EApp (EApp (EVar "entryArityKey") (EVar "m")) (EVar "word"))) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EApp (EApp (EVar "addTarget") (EApp (EVar "unitTag") (EVar "linked"))) (EVar "key")) (EApp (EApp (EVar "SelfEntry") (EVar "m")) (EVar "word"))) (EApp (EApp (EMethodRef "map") (EVar "entryClause")) (EVar "row"))) (EVar "table"))) (arm (PCon "None") () (EVar "table")))))))
(DTypeSig false "foreignArity" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "Read") (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "foreignArity" ((PVar "linked") (PVar "arities") (PCon "ReadName" (PVar "f"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "arities")) (EVar "arities") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EFieldAccess (EVar "linked") "linkedTables") "ltArities")) (arm (PCon "Some" (PVar "arity")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (EVar "arity")) (EVar "arities"))) (arm (PCon "None") () (EVar "arities")))))
(DFunDef false "foreignArity" (PWild (PVar "arities") (PCon "ReadRow" PWild PWild)) (EVar "arities"))
(DTypeSig false "maxCopyBody" (TyCon "Int"))
(DFunDef false "maxCopyBody" () (ELit (LInt 120)))
(DTypeSig false "maxCopiedNodes" (TyCon "Int"))
(DFunDef false "maxCopiedNodes" () (ELit (LInt 262144)))
(DData Private "SelfRef" () ((variant "SelfBind" (ConPos (TyCon "String"))) (variant "SelfEntry" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Private "Target" () ((variant "Target" (ConNamed (field "tgName" (TyCon "String")) (field "tgSelf" (TyCon "SelfRef")) (field "tgClauses" (TyApp (TyCon "List") (TyCon "CClause"))) (field "tgArity" (TyCon "Int")) (field "tgStatic" (TyApp (TyCon "List") (TyCon "Int"))) (field "tgFloated" (TyApp (TyCon "List") (TyCon "CBind")))))) ())
(DTypeSig false "targetTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyCon "Target"))))))
(DFunDef false "targetTable" ((PVar "noInline") (PVar "binds") (PVar "impls")) (EBlock (DoLet false false (PVar "denied") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoLet false false (PVar "fromBinds") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "denied")) (EVar "acc") (EApp (EApp (EApp (EApp (EApp (EVar "addTarget") (ELit (LString ""))) (EVar "name")) (EApp (EVar "SelfBind") (EVar "name"))) (EVar "clauses")) (EVar "acc"))))) (EVar "omEmpty")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "row"))) (EMatch (EVar "row") (arm (PCons (PVar "first") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "addTarget") (ELit (LString ""))) (EVar "key")) (EApp (EApp (EVar "SelfEntry") (EApp (EVar "entryMethod") (EVar "first"))) (EApp (EVar "entryKey") (EVar "first")))) (EApp (EApp (EMethodRef "map") (EVar "entryClause")) (EVar "row"))) (EVar "acc"))) (arm (PList) () (EVar "acc"))))) (EVar "fromBinds")) (EApp (EVar "entryRows") (EVar "impls"))))))
(DTypeSig false "addTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyApp (TyCon "OrdMap") (TyCon "Target"))))))))
(DFunDef false "addTarget" ((PVar "salt") (PVar "key") (PVar "self") (PVar "clauses") (PVar "acc")) (EMatch (EApp (EVar "sharedArity") (EVar "clauses")) (arm (PCon "Some" (PVar "arity")) () (EBlock (DoLet false false (PVar "size") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses"))) (DoLet false false (PVar "static") (EIf (EBinOp "||" (EBinOp ">" (EVar "size") (EVar "maxCopyBody")) (EApp (EApp (EDictApp "any") (EVar "dictClause")) (EVar "clauses"))) (EListLit) (EApp (EApp (EMethodRef "filter") (EApp (EApp (EApp (EVar "staticAt") (EVar "self")) (EVar "arity")) (EVar "clauses"))) (ERangeList (ELit (LInt 0)) (EVar "arity") false)))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "static")) (EVar "acc") (EBlock (DoLet false false (PTuple (PVar "floatedClauses") (PVar "floated")) (EApp (EApp (EVar "floatClosed") (EBinOp "++" (EVar "key") (EVar "salt"))) (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ERecordCreate "Target" ((fa "tgName" (EVar "key")) (fa "tgSelf" (EVar "self")) (fa "tgClauses" (EVar "floatedClauses")) (fa "tgArity" (EVar "arity")) (fa "tgStatic" (EVar "static")) (fa "tgFloated" (EVar "floated"))))) (EVar "acc")))))))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "floatClosed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyTuple (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "CBind"))))))
(DFunDef false "floatClosed" ((PVar "key") (PVar "clauses")) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 8))) (EApp (EVar "sha256Hex") (EVar "key")))) (DoLet false false (PVar "floated") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EVar "floatGroup") (EVar "tag")) (EVar "floated"))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))) (EVar "clauses"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "reverse") (EUnOp "!" (EVar "floated")))))))
(DTypeSig false "floatGroup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "CBind"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))
(DFunDef false "floatGroup" ((PVar "tag") (PVar "floated") (PVar "scope") (PAs "e" (PCon "CLetGroup" (PVar "binds") PWild))) (EBlock (DoLet false false (PVar "siblings") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds"))) (DoLet false false (PVar "moving") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "closedMember") (EVar "scope")) (EVar "siblings"))) (EVar "binds")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "moving")) (EVar "e") (EBlock (DoLet false true (PVar "floatName") (ELam ((PVar "x")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$f"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))))) (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (EVar "floatName")) (EVar "moving"))) (DoExpr (EMatch (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EIf (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "moving")) (EApp (EVar "Some") (EApp (EVar "floatName") (EVar "x"))) (EVar "None")))) (EVar "e")) (arm (PCon "CLetGroup" (PVar "binds2") (PVar "body2")) () (EBlock (DoLet false false (PTuple (PVar "out") (PVar "stay")) (EApp (EApp (EVar "partition") (ELam ((PVar "b")) (EApp (EApp (EDictApp "elem") (EApp (EVar "bindName") (EVar "b"))) (EVar "names")))) (EVar "binds2"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "floated")) (EBinOp "++" (EApp (EVar "reverse") (EVar "out")) (EUnOp "!" (EVar "floated"))))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "stay")) (EVar "body2") (EApp (EApp (EVar "CLetGroup") (EVar "stay")) (EVar "body2")))))) (arm (PVar "other") () (EVar "other")))))))))
(DFunDef false "floatGroup" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "closedMember" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "closedMember" ((PVar "scope") (PVar "siblings") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "all") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "x")) (EBinOp "||" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "siblings"))))))) (EApp (EApp (EVar "freeNames") (EVar "params")) (EVar "body"))) (EApp (EVar "not") (EApp (EApp (EVar "readsDictionaryBesides") (EVar "params")) (EVar "body")))))))) (EVar "clauses")))
(DTypeSig false "readsDictionaryBesides" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readsDictionaryBesides" ((PVar "params") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EMatch (EVar "e") (arm (PCon "CMethod" PWild (PVar "ev")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "params"))))) (EApp (EVar "givenNames") (EVar "r"))))) (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext"))))) (arm (PCon "CDict" PWild (PVar "routes")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "params"))))) (EApp (EVar "givenNames") (EVar "r"))))) (EVar "routes"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "body")))
(DTypeSig false "dictClause" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "dictClause" ((PCon "CClause" (PVar "pats") PWild)) (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))
(DTypeSig false "sharedArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "sharedArity" ((PCons (PCon "CClause" (PVar "pats") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "arity") (EApp (EMethodRef "length") (EVar "pats"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "clauseArity") (EVar "c")) (EVar "arity")))) (EVar "rest"))) (EApp (EVar "Some") (EVar "arity")) (EVar "None")))))
(DFunDef false "sharedArity" ((PList)) (EVar "None"))
(DTypeSig false "clauseArity" (TyFun (TyCon "CClause") (TyCon "Int")))
(DFunDef false "clauseArity" ((PCon "CClause" (PVar "pats") PWild)) (EApp (EMethodRef "length") (EVar "pats")))
(DTypeSig false "entryRows" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "entryRows" ((PVar "impls")) (EBlock (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "rowKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "ent") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EVar "impls"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "grouped"))))))) (EApp (EVar "omKeys") (EVar "grouped"))))))
(DTypeSig false "rowKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rowKey" ((PVar "method") (PVar "word")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$row")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "word")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))
(DTypeSig false "staticAt" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "staticAt" ((PVar "self") (PVar "arity") (PVar "clauses") (PVar "p")) (EBinOp "&&" (EApp (EApp (EDictApp "any") (EApp (EVar "readsParam") (EVar "p"))) (EVar "clauses")) (EApp (EApp (EApp (EApp (EVar "staticByAudit") (EVar "self")) (EVar "arity")) (EVar "clauses")) (EVar "p"))))
(DTypeSig false "readsParam" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "readsParam" ((PVar "p") (PCon "CClause" (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "get") (EVar "p")) (EVar "pats")) (arm (PCon "Some" (PCon "PVar" (PVar "v") PWild PWild)) () (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "isVarNamed") (EVar "v")) (EVar "e"))))) (EVar "False")) (EVar "body"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isVarNamed" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isVarNamed" ((PVar "v") (PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "v")))
(DFunDef false "isVarNamed" (PWild PWild) (EVar "False"))
(DTypeSig false "staticByAudit" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "staticByAudit" ((PVar "self") (PVar "arity") (PVar "clauses") (PVar "p")) (EBlock (DoLet false false (PVar "audits") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "clauseAudit") (EVar "self")) (EVar "arity")) (EVar "p"))) (EVar "clauses"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "a")) (EFieldAccess (EVar "a") "auOk"))) (EVar "audits")) (EApp (EApp (EDictApp "any") (ELam ((PVar "a")) (EBinOp "&&" (EFieldAccess (EVar "a") "auApplied") (EBinOp "||" (EFieldAccess (EVar "a") "auRecursive") (EFieldAccess (EVar "a") "auLocal"))))) (EVar "audits"))))))
(DData Private "Audit" () ((variant "Audit" (ConNamed (field "auOk" (TyCon "Bool")) (field "auRecursive" (TyCon "Bool")) (field "auApplied" (TyCon "Bool")) (field "auLocal" (TyCon "Bool"))))) ())
(DTypeSig false "clauseAudit" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Audit"))))))
(DFunDef false "clauseAudit" ((PVar "self") (PVar "arity") (PVar "p") (PCon "CClause" (PVar "pats") (PVar "body"))) (EMatch (EApp (EApp (EVar "get") (EVar "p")) (EVar "pats")) (arm (PCon "Some" (PCon "PVar" (PVar "v") PWild PWild)) () (EBlock (DoLet false false (PVar "counts") (EApp (EVar "Ref") (ERecordCreate "Counts" ((fa "reads" (ELit (LInt 0))) (fa "heads" (ELit (LInt 0))) (fa "passes" (ELit (LInt 0))) (fa "selfRefs" (ELit (LInt 0))) (fa "selfCalls" (ELit (LInt 0))) (fa "bad" (EVar "False")))))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EApp (EVar "countSite") (EVar "self")) (EVar "arity")) (EVar "p")) (EVar "v")) (EVar "counts"))) (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "removeAt") (EVar "p")) (EVar "pats"))) (EVar "omEmpty"))) (EVar "body"))) (DoLet false false (PVar "c") (EUnOp "!" (EVar "counts"))) (DoExpr (ERecordCreate "Audit" ((fa "auOk" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "c") "bad")) (EBinOp "==" (EFieldAccess (EVar "c") "reads") (EBinOp "+" (EFieldAccess (EVar "c") "heads") (EFieldAccess (EVar "c") "passes")))) (EBinOp "==" (EFieldAccess (EVar "c") "selfRefs") (EFieldAccess (EVar "c") "selfCalls")))) (fa "auRecursive" (EBinOp ">" (EFieldAccess (EVar "c") "selfCalls") (ELit (LInt 0)))) (fa "auApplied" (EBinOp ">" (EFieldAccess (EVar "c") "heads") (ELit (LInt 0)))) (fa "auLocal" (EApp (EApp (EVar "appliedLocally") (EVar "v")) (EVar "body")))))))) (arm (PCon "Some" (PCon "PWild")) () (EBlock (DoLet false false (PVar "refs") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "e")) (EBlock (DoExpr (EIf (EApp (EApp (EApp (EVar "isSelfRef") (EVar "self")) (EVar "scope")) (EVar "e")) (EApp (EApp (EVar "$setRef") (EVar "refs")) (EBinOp "+" (EUnOp "!" (EVar "refs")) (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EVar "e"))))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (ERecordCreate "Audit" ((fa "auOk" (EBinOp "==" (EUnOp "!" (EVar "refs")) (ELit (LInt 0)))) (fa "auRecursive" (EVar "False")) (fa "auApplied" (EVar "False")) (fa "auLocal" (EVar "False"))))))) (arm PWild () (ERecordCreate "Audit" ((fa "auOk" (EVar "False")) (fa "auRecursive" (EVar "False")) (fa "auApplied" (EVar "False")) (fa "auLocal" (EVar "False")))))))
(DTypeSig false "appliedLocally" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "appliedLocally" ((PVar "v") (PVar "body")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EMatch (EVar "e") (arm (PCon "CLetGroup" (PVar "binds") PWild) () (EApp (EApp (EDictApp "any") (EApp (EVar "bindApplies") (EVar "v"))) (EVar "binds"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "body")))
(DTypeSig false "bindApplies" (TyFun (TyCon "String") (TyFun (TyCon "CBind") (TyCon "Bool"))))
(DFunDef false "bindApplies" ((PVar "v") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "any") (ELam ((PCon "CClause" PWild (PVar "b"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EMatch (EVar "e") (arm (PCon "CApp" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EBinOp "==" (EVar "x") (EVar "v"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "b")))) (EVar "clauses")))
(DData Private "Counts" () ((variant "Counts" (ConNamed (field "reads" (TyCon "Int")) (field "heads" (TyCon "Int")) (field "passes" (TyCon "Int")) (field "selfRefs" (TyCon "Int")) (field "selfCalls" (TyCon "Int")) (field "bad" (TyCon "Bool"))))) ())
(DTypeSig false "countSite" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "Counts")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))))
(DFunDef false "countSite" ((PVar "self") (PVar "arity") (PVar "p") (PVar "v") (PVar "counts") (PVar "scope") (PVar "e")) (EBlock (DoLet false false (PVar "c") (EUnOp "!" (EVar "counts"))) (DoLet false false (PVar "visible") (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "v")) (EVar "scope")))) (DoLet false false (PVar "next") (EMatch (EVar "e") (arm (PCon "CVar" (PVar "x") PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "v")) (EVar "visible")))) (ERecordUpdate (EVar "c") ((fa "reads" (EBinOp "+" (EFieldAccess (EVar "c") "reads") (ELit (LInt 1))))))) (arm (PCon "CApp" (PCon "CVar" (PVar "x") PWild) PWild PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "v")) (EVar "visible")))) (ERecordUpdate (EVar "c") ((fa "heads" (EBinOp "+" (EFieldAccess (EVar "c") "heads") (ELit (LInt 1))))))) (arm (PCon "CApp" (PVar "head") (PVar "args") PWild) ((GBool (EApp (EApp (EApp (EVar "isSelfRef") (EVar "self")) (EVar "scope")) (EVar "head")))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "args")) (EVar "arity")) (EApp (EApp (EApp (EVar "passesOn") (EVar "v")) (EVar "visible")) (EApp (EApp (EVar "get") (EVar "p")) (EVar "args")))) (ERecordUpdate (EVar "c") ((fa "passes" (EBinOp "+" (EFieldAccess (EVar "c") "passes") (ELit (LInt 1)))) (fa "selfCalls" (EBinOp "+" (EFieldAccess (EVar "c") "selfCalls") (ELit (LInt 1)))))) (ERecordUpdate (EVar "c") ((fa "bad" (EVar "True")))))) (arm PWild () (EVar "c")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counts")) (EIf (EApp (EApp (EApp (EVar "isSelfRef") (EVar "self")) (EVar "scope")) (EVar "e")) (ERecordUpdate (EVar "next") ((fa "selfRefs" (EBinOp "+" (EFieldAccess (EVar "next") "selfRefs") (ELit (LInt 1)))))) (EVar "next")))) (DoExpr (EVar "e"))))
(DTypeSig false "passesOn" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "passesOn" ((PVar "v") (PVar "visible") (PCon "Some" (PCon "CVar" (PVar "x") PWild))) (EBinOp "&&" (EVar "visible") (EBinOp "==" (EVar "x") (EVar "v"))))
(DFunDef false "passesOn" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "isSelfRef" (TyFun (TyCon "SelfRef") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isSelfRef" ((PCon "SelfBind" (PVar "name")) (PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))))
(DFunDef false "isSelfRef" ((PCon "SelfEntry" (PVar "method") (PVar "word")) PWild (PCon "CMethod" (PVar "m") (PVar "ev"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "m") (EVar "method")) (EApp (EVar "closedEvidence") (EVar "ev"))) (EBinOp "==" (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "Some") (EVar "word")))))
(DFunDef false "isSelfRef" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "closedEvidence" (TyFun (TyCon "MethodEvidence") (TyCon "Bool")))
(DFunDef false "closedEvidence" ((PVar "ev")) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" PWild PWild PWild) () (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "ev") "mePrereqs")) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "ev") "meContext")))) (arm PWild () (EVar "False"))))
(DData Private "ArgFacts" () ((variant "ArgFacts" (ConNamed (field "afArities" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "afWork" (TyCon "OccurrenceWork"))))) ())
(DTypeSig false "arityTable" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "arityTable" ((PVar "binds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EMethodRef "length") (EVar "pats"))) (EVar "acc"))) (arm (PList) () (EVar "acc"))))) (EVar "omEmpty")) (EVar "binds")))
(DData Private "Made" () ((variant "Made" (ConNamed (field "workers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "byKey" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "copied" (TyCon "Int")) (field "copiedFrom" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "sources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "caller" (TyCon "String")) (field "site" (TyCon "String")) (field "callers" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "tag" (TyCon "String"))))) ())
(DData Private "Value" () ((variant "Value" (ConNamed (field "vaTemplate" (TyCon "CExpr")) (field "vaFree" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))))))) ())
(DTypeSig false "rewriteBind" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Made")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "CBind")))))))
(DFunDef false "rewriteBind" ((PVar "table") (PVar "known") (PVar "made") (PVar "facts") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "made")) (ERecordUpdate (EUnOp "!" (EVar "made")) ((fa "caller" (EVar "name")) (fa "site" (EVar "name")))))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "binderIds") (EVar "facts")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EListLit (EVar "b"))) (EListLit)) (EListLit)) (EListLit)) (EListLit)) (EVar "facts")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EVar "rewriteSite") (EVar "table")) (EVar "known")) (EVar "made")) (EVar "ids"))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))))
(DTypeSig false "rewriteEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Made")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))))))
(DFunDef false "rewriteEntry" ((PVar "table") (PVar "known") (PVar "made") (PVar "facts") (PVar "ent")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "made")) (ERecordUpdate (EUnOp "!" (EVar "made")) ((fa "caller" (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "ent"))) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "moduleOwner") (EVar "mid"))) (arm (PCon "None") () (ELit (LString ""))))) (fa "site" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EApp (EVar "entryKey") (EVar "ent"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "ent")))) (ELit (LString "")))))))) (DoLet false false (PVar "alone") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EListLit)) (EListLit)) (EListLit)) (EListLit (EVar "ent"))) (EListLit)) (EVar "facts"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "binderIds") (EVar "facts")) (EVar "alone"))) (DoExpr (EMatch (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EApp (EApp (EVar "rewriteSite") (EVar "table")) (EVar "known")) (EVar "made")) (EVar "ids"))) (EVar "alone")) (arm (PCon "CProgram" PWild PWild PWild (PList (PVar "out")) PWild PWild) () (EVar "out")) (arm PWild () (EVar "ent"))))))
(DTypeSig false "binderIds" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))))))
(DFunDef false "binderIds" (PWild (PVar "prog")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false PWild (EApp (EApp (EVar "mapProgramBinders") (ELam ((PVar "site") (PVar "x") (PVar "bid")) (EBlock (DoExpr (EMatch (EVar "site") (arm (PCon "PatternBinder" PWild) () (EApp (EApp (EVar "$setRef") (EVar "seen")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EVar "seen"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "Some") (EVar "bid"))) (EUnOp "!" (EVar "seen")))) (arm (PCon "Some" (PCon "Some" (PVar "old"))) ((GBool (EBinOp "==" (EVar "old") (EVar "bid")))) (EUnOp "!" (EVar "seen"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "None")) (EUnOp "!" (EVar "seen"))))))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "bid"))))) (EVar "prog"))) (DoExpr (EUnOp "!" (EVar "seen")))))
(DTypeSig false "rewriteSite" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "Ref") (TyCon "Made")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "rewriteSite" ((PVar "table") (PVar "known") (PVar "made") (PVar "ids") (PVar "scope") (PAs "e" (PCon "CApp" (PVar "head") (PVar "args") (PVar "site")))) (EMatch (EApp (EApp (EApp (EVar "targetAt") (EVar "table")) (EVar "scope")) (EVar "head")) (arm (PCon "Some" (PVar "tgt")) ((GBool (EBinOp "==" (EApp (EMethodRef "length") (EVar "args")) (EFieldAccess (EVar "tgt") "tgArity")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "firstValue") (EVar "known")) (EVar "ids")) (EVar "scope")) (EVar "args")) (EFieldAccess (EVar "tgt") "tgStatic")) (arm (PCon "Some" (PTuple PWild (PVar "value"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "args")) (ELit (LInt 1))) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "value") "vaFree"))))) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "p") (PVar "value"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "workerFor") (EVar "made")) (EVar "tgt")) (EVar "p")) (EVar "value")) (arm (PCon "Some" (PVar "worker")) () (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "worker")) (EVar "AGlobal"))) (EBinOp "++" (EApp (EApp (EVar "removeAt") (EVar "p")) (EVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fv")) (EApp (EApp (EVar "CVar") (EApp (EVar "fst") (EVar "fv"))) (EVar "AGlobal")))) (EFieldAccess (EVar "value") "vaFree")))) (EVar "site"))) (arm (PCon "None") () (EVar "e")))) (arm (PCon "None") () (EVar "e")))) (arm PWild () (EVar "e"))))
(DFunDef false "rewriteSite" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "targetAt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Target")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Target"))))))
(DFunDef false "targetAt" ((PVar "table") (PVar "scope") (PCon "CVar" (PVar "f") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "table"))))
(DFunDef false "targetAt" ((PVar "table") PWild (PCon "CMethod" (PVar "m") (PVar "ev"))) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" (PVar "word") PWild PWild) ((GBool (EApp (EVar "closedEvidence") (EVar "ev")))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "rowKey") (EVar "m")) (EVar "word"))) (EVar "table"))) (arm PWild () (EVar "None"))))
(DFunDef false "targetAt" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "firstValue" (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Value")))))))))
(DFunDef false "firstValue" ((PVar "known") (PVar "ids") (PVar "scope") (PVar "args") (PVar "positions")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EApp (EVar "get") (EVar "p")) (EVar "args")) (arm (PCon "Some" (PVar "arg")) () (EMatch (EApp (EApp (EApp (EApp (EVar "knownValue") (EVar "known")) (EVar "ids")) (EVar "scope")) (EVar "arg")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Some") (ETuple (EVar "p") (EVar "value")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))) (clause ((PList)) (EVar "None")))) (EApp (EVar "go") (EVar "positions"))))
(DTypeSig false "knownValue" (TyFun (TyCon "ArgFacts") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Value")))))))
(DFunDef false "knownValue" (PWild (PVar "ids") (PVar "scope") (PAs "lam" (PCon "CLam" PWild PWild))) (EIf (EApp (EVar "readsGivenOrAssigns") (EVar "lam")) (EVar "None") (EApp (EApp (EApp (EVar "closeOver") (EVar "ids")) (EVar "scope")) (EVar "lam"))))
(DFunDef false "knownValue" ((PVar "known") PWild (PVar "scope") (PAs "e" (PCon "CVar" (PVar "f") PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EVar "None") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "known") "afArities")) (arm (PCon "Some" (PVar "arity")) ((GBool (EBinOp ">" (EVar "arity") (ELit (LInt 0))))) (EApp (EVar "Some") (ERecordCreate "Value" ((fa "vaTemplate" (EVar "e")) (fa "vaFree" (EListLit)))))) (arm PWild () (EVar "None")))))
(DFunDef false "knownValue" ((PVar "known") (PVar "ids") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "partial") PWild))) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EVar "isAtom")) (EVar "partial")))) (EVar "None") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "known") "afArities")) (arm (PCon "Some" (PVar "arity")) ((GBool (EBinOp ">" (EVar "arity") (EApp (EMethodRef "length") (EVar "partial"))))) (EApp (EApp (EApp (EVar "closeOver") (EVar "ids")) (EVar "scope")) (EVar "e"))) (arm PWild () (EVar "None")))))
(DFunDef false "knownValue" ((PVar "known") PWild PWild (PAs "e" (PCon "CMethod" PWild (PVar "ev")))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "closedEvidence") (EVar "ev")) (EBinOp ">" (EFieldAccess (EVar "ev") "meArity") (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EApp (EVar "occurrenceRuns") (EFieldAccess (EVar "known") "afWork")) (EVar "e")))) (EApp (EVar "Some") (ERecordCreate "Value" ((fa "vaTemplate" (EVar "e")) (fa "vaFree" (EListLit))))) (EVar "None")))
(DFunDef false "knownValue" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "isAtom" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isAtom" ((PCon "CVar" PWild PWild)) (EVar "True"))
(DFunDef false "isAtom" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isAtom" (PWild) (EVar "False"))
(DTypeSig false "readsGivenOrAssigns" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "readsGivenOrAssigns" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "givenOrAssign") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "givenOrAssign" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "givenOrAssign" ((PCon "CMethod" PWild (PVar "ev"))) (EBinOp "||" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "givenNames") (EFieldAccess (EVar "ev") "meDispatch")))) (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "givenNames") (EVar "r")))))) (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))))
(DFunDef false "givenOrAssign" ((PCon "CDict" PWild (PVar "routes"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "givenNames") (EVar "r")))))) (EVar "routes")))
(DFunDef false "givenOrAssign" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EVar "isAssign")) (EVar "stmts")))
(DFunDef false "givenOrAssign" (PWild) (EVar "False"))
(DTypeSig false "isAssign" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "isAssign" ((PCon "CSAssign" PWild PWild)) (EVar "True"))
(DFunDef false "isAssign" (PWild) (EVar "False"))
(DTypeSig false "closeOver" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Value"))))))
(DFunDef false "closeOver" ((PVar "ids") (PVar "scope") (PVar "e")) (ELet false (PVar "locals") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EVar "dedup") (EApp (EVar "reverse") (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "e"))))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "readsLocalDict") (EVar "locals")) (EVar "e")) (EVar "None") (EApp (EApp (EMethodRef "traverse") (EApp (EVar "localId") (EVar "ids"))) (EVar "locals")))) (ELam ((PVar "free")) (ELet false (PVar "renames") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PTuple (PVar "x") PWild))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "freeParam") (EVar "i"))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "indexed") (EVar "free"))) (EApp (EVar "Some") (ERecordCreate "Value" ((fa "vaTemplate" (EApp (EApp (EVar "renameFree") (EVar "renames")) (EVar "e"))) (fa "vaFree" (EVar "free"))))))))))
(DTypeSig false "readsLocalDict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "readsLocalDict" ((PVar "locals") (PVar "e")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EVar "locals")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "dictOf") (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))))
(DTypeSig false "dictOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "dictOf" ((PVar "names") (PCon "CDict" (PVar "f") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "names")))
(DFunDef false "dictOf" (PWild PWild) (EVar "False"))
(DTypeSig false "localId" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "BinderId"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "BinderId"))))))
(DFunDef false "localId" ((PVar "ids") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "ids")) (arm (PCon "Some" (PCon "Some" (PVar "bid"))) () (EApp (EVar "Some") (ETuple (EVar "x") (EVar "bid")))) (arm PWild () (EVar "None"))))
(DTypeSig false "freeParam" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "freeParam" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$sa")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "renameFree" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "renameFree" ((PVar "renames") (PVar "e")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "n")) (EMatch (EVar "n") (arm (PCon "CVar" (PVar "x") (PVar "addr")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EApp (EApp (EVar "CVar") (EApp (EApp (EVar "optionOr") (EVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "renames")))) (EVar "addr"))) (arm PWild () (EVar "n"))))) (EVar "omEmpty")) (EVar "e")))
(DTypeSig false "workerFor" (TyFun (TyApp (TyCon "Ref") (TyCon "Made")) (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "workerFor" ((PVar "made") (PVar "tgt") (PVar "p") (PVar "value")) (EBlock (DoLet false false (PVar "m") (EUnOp "!" (EVar "made"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "copyKey") (EVar "tgt")) (EVar "p")) (EVar "value"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "m") "byKey")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "Some") (EVar "name"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "freeName") (EVar "tgt")) (EFieldAccess (EVar "m") "sources")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "siteKey") (EVar "tgt")) (EVar "p")) (EVar "value")) (EFieldAccess (EVar "m") "site")) (EFieldAccess (EVar "m") "tag")))) (DoLet false false (PVar "tag") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 8))) (ELit (LInt 24))) (EVar "name"))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "localsApart") (EVar "tag")) (EApp (EApp (EApp (EApp (EApp (EVar "copyClause") (EVar "tgt")) (EVar "p")) (EVar "value")) (EVar "name")) (EVar "c"))))) (EFieldAccess (EVar "tgt") "tgClauses"))) (EVar "noDeclLoc")) (EVar "noBinderId"))) (DoLet false false (PVar "size") (EApp (EVar "workerSize") (EVar "worker"))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EFieldAccess (EVar "m") "copied") (EVar "size")) (EVar "maxCopiedNodes")) (EVar "None") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "made")) (ERecordUpdate (EVar "m") ((fa "workers" (EBinOp "::" (EVar "worker") (EFieldAccess (EVar "m") "workers"))) (fa "copiedFrom" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "tgt") "tgName")) (ELit LUnit)) (EFieldAccess (EVar "m") "copiedFrom"))) (fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EFieldAccess (EVar "tgt") "tgName")) (EFieldAccess (EVar "m") "sources"))) (fa "callers" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EFieldAccess (EVar "m") "caller")) (EFieldAccess (EVar "m") "callers"))) (fa "byKey" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "name")) (EFieldAccess (EVar "m") "byKey"))) (fa "copied" (EBinOp "+" (EFieldAccess (EVar "m") "copied") (EVar "size"))))))) (DoExpr (EApp (EVar "Some") (EVar "name"))))))))))))
(DTypeSig false "freeName" (TyFun (TyCon "Target") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "freeName" ((PVar "tgt") (PVar "sources") (PVar "key")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "copyName") (EVar "tgt")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (EVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "sources")) (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "name"))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "copyName" (TyFun (TyCon "Target") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "copyName" ((PVar "tgt") (PVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "copyPrefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 16))) (EApp (EVar "sha256Hex") (EVar "key"))))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EApp (EVar "selfLabel") (EFieldAccess (EVar "tgt") "tgSelf")))) (ELit (LString ""))))
(DTypeSig false "copyPrefix" (TyCon "String"))
(DFunDef false "copyPrefix" () (ELit (LString "$static$")))
(DTypeSig false "selfLabel" (TyFun (TyCon "SelfRef") (TyCon "String")))
(DFunDef false "selfLabel" ((PCon "SelfBind" (PVar "name"))) (EVar "name"))
(DFunDef false "selfLabel" ((PCon "SelfEntry" (PVar "method") PWild)) (EVar "method"))
(DTypeSig false "valueSexp" (TyFun (TyCon "Value") (TyCon "String")))
(DFunDef false "valueSexp" ((PVar "value")) (EApp (EApp (EVar "cexprSexp") (EVar "faithfulSexpMode")) (EFieldAccess (EVar "value") "vaTemplate")))
(DTypeSig false "valuePlaces" (TyFun (TyCon "Value") (TyCon "String")))
(DFunDef false "valuePlaces" ((PVar "value")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "++" (EApp (EVar "raisePlaces") (EVar "e")) (EVar "acc")))) (EListLit)) (EFieldAccess (EVar "value") "vaTemplate"))))
(DTypeSig false "raisePlaces" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "raisePlaces" ((PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") (PVar "site"))) (EIf (EBinOp "||" (EApp (EApp (EDictApp "elem") (EVar "op")) (EListLit (ELit (LString "/")) (ELit (LString "%")))) (EApp (EApp (EVar "checksOverflow") (EVar "op")) (EVar "tag"))) (EListLit (EApp (EVar "placeKey") (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "raisePlaces" ((PCon "CUnOp" (PVar "op") PWild (PVar "tag") (PVar "site"))) (EIf (EApp (EApp (EVar "checksOverflow") (EVar "op")) (EVar "tag")) (EListLit (EApp (EVar "placeKey") (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "raisePlaces" ((PCon "CApp" (PCon "CVar" (PVar "name") PWild) PWild (PAs "call" (PCon "CallSite" PWild PWild (PVar "site"))))) (EIf (EBinOp "&&" (EApp (EVar "isSited") (EVar "call")) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "abortingExterns"))) (EListLit (EApp (EVar "placeKey") (EVar "site"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "raisePlaces" ((PCon "CLetGroup" (PVar "binds") PWild)) (EApp (EApp (EMethodRef "map") (EVar "bindPlace")) (EVar "binds")))
(DFunDef false "raisePlaces" ((PCon "CDecision" PWild PWild (PVar "tree"))) (EApp (EVar "missPlace") (EVar "tree")))
(DFunDef false "raisePlaces" (PWild) (EListLit))
(DTypeSig false "checksOverflow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "checksOverflow" ((PVar "op") (PVar "tag")) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")))) (EApp (EApp (EDictApp "elem") (EVar "tag")) (EListLit (ELit (LString "")) (ELit (LString "Int"))))))
(DTypeSig false "bindPlace" (TyFun (TyCon "CBind") (TyCon "String")))
(DFunDef false "bindPlace" ((PCon "CBind" PWild PWild (PVar "site") PWild)) (EApp (EVar "placeKey") (EVar "site")))
(DTypeSig false "missPlace" (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "missPlace" ((PCon "CTFail" (PCon "NoArm" (PVar "site")))) (EListLit (EApp (EVar "placeKey") (EVar "site"))))
(DFunDef false "missPlace" ((PCon "CTFail" (PCon "LetRefuted" (PVar "site")))) (EListLit (EApp (EVar "placeKey") (EVar "site"))))
(DFunDef false "missPlace" ((PCon "CTFail" (PCon "VariantMiss" (PVar "site") PWild))) (EListLit (EApp (EVar "placeKey") (EVar "site"))))
(DFunDef false "missPlace" ((PCon "CTLeaf" PWild)) (EListLit))
(DFunDef false "missPlace" ((PCon "CTGuard" PWild (PVar "onFail"))) (EApp (EVar "missPlace") (EVar "onFail")))
(DFunDef false "missPlace" ((PCon "CTDrop" (PVar "rest"))) (EApp (EVar "missPlace") (EVar "rest")))
(DFunDef false "missPlace" ((PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EMatch (EApp (EVar "missPlace") (EVar "fallback")) (arm (PList) () (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EDictApp "flatMap") (EVar "branchPlace")) (EVar "branches")))) (arm (PVar "place") () (EVar "place"))))
(DTypeSig false "branchPlace" (TyFun (TyCon "CTBranch") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "branchPlace" ((PCon "CTBranch" PWild (PVar "tree"))) (EApp (EVar "missPlace") (EVar "tree")))
(DTypeSig false "placeKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "placeKey" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "column") PWild PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "file")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "column")))) (ELit (LString ""))))
(DTypeSig false "copyKey" (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyCon "String")))))
(DFunDef false "copyKey" ((PVar "tgt") (PVar "p") (PVar "value")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fv")) (EApp (EVar "bidKey") (EApp (EVar "snd") (EVar "fv"))))) (EFieldAccess (EVar "value") "vaFree")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EFieldAccess (EVar "tgt") "tgName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "p")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "ids"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "valueSexp") (EVar "value")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "valuePlaces") (EVar "value")))) (ELit (LString ""))))))
(DTypeSig false "siteKey" (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "siteKey" ((PVar "tgt") (PVar "p") (PVar "value") (PVar "site")) (EMatch (EFieldAccess (EVar "value") "vaFree") (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EFieldAccess (EVar "tgt") "tgName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "p")))) (ELit (LString "||"))) (EApp (EVar "$core.display") (EApp (EVar "valueSexp") (EVar "value")))) (ELit (LString "")))) (arm (PVar "free") () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "fv")) (EApp (EVar "lenKey") (EApp (EVar "fst") (EVar "fv"))))) (EVar "free")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EFieldAccess (EVar "tgt") "tgName")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "p")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "site")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EVar "valueSexp") (EVar "value")))) (ELit (LString ""))))))))
(DTypeSig false "bidKey" (TyFun (TyCon "BinderId") (TyCon "String")))
(DFunDef false "bidKey" ((PCon "BinderId" (PVar "file") (PVar "n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "file")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))
(DTypeSig false "workerSize" (TyFun (TyCon "CBind") (TyCon "Int")))
(DFunDef false "workerSize" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses")))
(DTypeSig false "copyClause" (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyCon "CClause")))))))
(DFunDef false "copyClause" ((PVar "tgt") (PVar "p") (PVar "value") (PVar "worker") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "extra") (EApp (EApp (EMethodRef "map") (ELam ((PVar "iv")) (EMatch (EVar "iv") (arm (PTuple (PVar "i") (PTuple PWild (PVar "bid"))) () (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "freeParam") (EVar "i"))) (EVar "noDeclLoc")) (EVar "bid")))))) (EApp (EVar "indexed") (EFieldAccess (EVar "value") "vaFree")))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "removeAt") (EVar "p")) (EVar "pats"))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "p")) (EVar "pats")) (arm (PCon "Some" (PCon "PVar" (PVar "v") PWild PWild)) () (EBlock (DoLet false false (PVar "copies") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "kept") (EVar "extra"))) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "copySite") (EVar "tgt")) (EVar "p")) (EVar "value")) (EVar "worker")) (EVar "v")) (EVar "copies"))) (EApp (EApp (EVar "bindPats") (EBinOp "++" (EVar "kept") (EVar "extra"))) (EVar "omEmpty"))) (EVar "body")))))) (arm PWild () (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "kept") (EVar "extra"))) (EVar "body")))))))
(DTypeSig false "localsApart" (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "localsApart" ((PVar "tag") (PAs "clause" (PCon "CClause" (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "locals") (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EMatch (EVar "e") (arm (PCon "CLetGroup" (PVar "binds") PWild) () (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EListLit)) (EVar "body"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "locals")) (EVar "clause") (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EIf (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "locals")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "")))) (EVar "None")))) (EVar "body")))))))
(DTypeSig false "copySite" (TyFun (TyCon "Target") (TyFun (TyCon "Int") (TyFun (TyCon "Value") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))))
(DFunDef false "copySite" (PWild PWild (PVar "value") PWild (PVar "v") (PVar "copies") (PVar "scope") (PCon "CApp" (PCon "CVar" (PVar "x") PWild) (PVar "args") (PVar "site"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "v")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "v")) (EVar "scope")))) (EApp (EApp (EApp (EVar "applied") (EApp (EApp (EVar "instance") (EVar "copies")) (EFieldAccess (EVar "value") "vaTemplate"))) (EVar "args")) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "copySite" ((PVar "tgt") (PVar "p") (PVar "value") (PVar "worker") PWild PWild (PVar "scope") (PCon "CApp" (PVar "head") (PVar "args") (PVar "site"))) (EIf (EApp (EApp (EApp (EVar "isSelfRef") (EFieldAccess (EVar "tgt") "tgSelf")) (EVar "scope")) (EVar "head")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EVar "worker")) (EVar "AGlobal"))) (EBinOp "++" (EApp (EApp (EVar "removeAt") (EVar "p")) (EVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "iv")) (EApp (EApp (EVar "CVar") (EApp (EVar "freeParam") (EApp (EVar "fst") (EVar "iv")))) (EVar "AGlobal")))) (EApp (EVar "indexed") (EFieldAccess (EVar "value") "vaFree"))))) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "copySite" (PWild PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "instance" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "instance" ((PVar "copies") (PAs "lam" (PCon "CLam" PWild PWild))) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "copies"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "copies")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$sa"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))) (EVar "lam")))))
(DFunDef false "instance" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "applied" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallSite") (TyCon "CExpr")))))
(DFunDef false "applied" ((PCon "CApp" (PVar "f") (PVar "partial") PWild) (PVar "args") (PVar "site")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "partial") (EVar "args"))) (EVar "site")))
(DFunDef false "applied" ((PVar "f") (PVar "args") (PVar "site")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "args")) (EVar "site")))
