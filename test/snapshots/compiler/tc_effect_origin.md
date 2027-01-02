# META
source_lines=652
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
--
-- A refusal of a value as built outside a root the caller chooses names the local function
-- that lost the root's bound, where that is what happened.

import types.tc_diag_text.{
  locWithin, pastRootHelp, selfCallNote, unreadResultNote, writtenNames
}
import types.tc_expr_shape.{endsIn, occurrenceName}
import types.publish.{Behind(..), TcDiag(..)}
import types.tc_mono.{locEq}
import types.repr.{Mono(..), Scheme(..), normalize}
import types.effect_rows.{EffRow, RowEntry, atomLabel, effrowLabels, rowEntries}
import frontend.ast.{
  BinderId, Decl(..), DoStmt(..), Expr(..), FunClause(..), LetBind(..), Lit(..),
  Loc(..), NameRef(..), Pat(..), Ty(..), patBoundNames, stripLocE
}
import frontend.ast_walk.{BodyOwner(..), DeclBody(..), childExprs, declBodies}
import frontend.desugar.{exprSpanLoc}
import map as M
import map.{Map}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omLookup
}
import support.util.{contains, isNonEmptyL, joinWith, setRefName}
import list.{drop, findMap, get, head, partition, reverse, tail, unique}
import string.{startsWith}
import string as S

-- The errors [diags] of the module [decls], each effect report saying where its label comes
-- from.  [typesOf] gives the type a name of the module's scope has, and is asked for once,
-- where there is such an error.
export
effectOriginHelps : (Unit -> String -> Option Scheme) ->
  List Decl ->
  List TcDiag ->
  List TcDiag
effectOriginHelps typesOf decls diags =
  if any (d => isNonEmptyL (labelsReported d) || losesBound d) diags then
    let bodies = flatMap declBodies decls
    let scope = Scope {
      scByLine = bodiesByLine bodies,
      scByName = bodiesByName bodies,
      scSigned = omFromNames (flatMap signedNames decls) omEmpty,
      scTypeOf = typesOf (),
    }
    map (originHelp scope >> literalHelp scope) diags
  else
    diags

data Scope = Scope {
  scByLine : Map Int (List DeclBody),
  scByName : OrdMap Expr,
  scSigned : OrdMap Unit,
  scTypeOf : String -> Option Scheme,
}

-- The bodies under each line they are on, in the order of [bodies]: a module has as many
-- reports as bodies at worst, and each report asks for the body it stands in.
bodiesByLine : List DeclBody -> Map Int (List DeclBody)
bodiesByLine bodies = fold held M.empty (reverse bodies)
  where
    held byLine (here@(DeclBody _ body)) = match exprSpanLoc body
      None => byLine
      Some (Loc _ first _ last _) =>
        fold
          (found line => M.insertWith (++) line [here] found)
          byLine
          [first..=last]

-- The bodies [loc] can be in: those on the line it starts on.
bodiesAt : Loc -> Map Int (List DeclBody) -> List DeclBody
bodiesAt (Loc _ line _ _ _) byLine = M.getOr [] line byLine

-- The first body of each name a clause or a `let` group of the module binds.
bodiesByName : List DeclBody -> OrdMap Expr
bodiesByName bodies = fold named omEmpty (reverse bodies)
  where
    named byName (DeclBody owner body) = match owner
      OwnerClause n _ => omInsert n body byName
      OwnerLetGroup n _ => omInsert n body byName
      _ => byName

-- Only a signature declares a name's type, so the wildcard is right for every other Decl.
signedNames : Decl -> List String
signedNames (DAttrib _ d) = signedNames d
signedNames (DTypeSig _ name _ _) = [name]
signedNames _ = []

-- ── the labels a report is about ─────────────────────────────────────────────

-- The labels the error [d] says are where they are not allowed, or on one side of two
-- types that must agree.  A label the place allows under a bound is not one: what is wrong
-- there is a value, not where the label comes from.
labelsReported : TcDiag -> List String
labelsReported (TcDiag _ _ _ _ _ _ behind) = match behind
  TcRowLeak leak => labelsBeyond leak.rlPerformed leak.rlAllowed
  TcRowsDiffer one other => labelsBeyond one other ++ labelsBeyond other one
  TcAlone | TcClash _ | TcPastRoots _ | TcAlsoAt _ _ => []

-- The labels of [row] that [allowed] does not hold.
labelsBeyond : List RowEntry -> List RowEntry -> List String
labelsBeyond row allowed =
  let held = map (e => e.reLabel) allowed
  unique (filter (l => not (contains l held)) (map (e => e.reLabel) row))

-- Whether a leak's text names nothing that refuses the label.
namesNoCause : Behind -> Bool
namesNoCause (TcRowLeak leak) = leak.rlWhy == ""
namesNoCause (TcAlone | TcClash _ | TcRowsDiffer _ _ | TcPastRoots _ | TcAlsoAt _ _) =
  False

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
  let alone = isNone help && namesNoCause behind
  match filterMap (sourceOf scope loc alone) labels
    [] => d
    found =>
      let sources = map (sentence (length labels)) (bySource found)
      let stored = option [] (n => [n]) (cellNote scope loc labels)
      let note = joinWith "; " (sources ++ stored)
      let both = option note (h => "\{h}; \{note}") help
      let parts = map (s => s.soPart) found
      let place = match parts
        (Some part) :: rest if all (== Some part) rest => part
        _ => loc
      TcDiag code sev (Some place) msg (Some both) fix behind
originHelp _ d = d

-- Whether the error [d] says the whole of a label is performed where the place allows some
-- of it.
losesBound : TcDiag -> Bool
losesBound (TcDiag _ _ _ _ _ _ (TcRowLeak leak)) =
  let allowed = map (e => e.reLabel) leak.rlAllowed
  any (e => contains e.reLabel allowed) leak.rlPerformed
losesBound _ = False

-- The refusal of a bound lost at a text written in the call of a local name: a function
-- type inside another type, or an alias of one, does not keep which argument its row names
-- (EFFECTS-SEMANTICS §4.1), so the text being written there does not help.
literalHelp : Scope -> TcDiag -> TcDiag
literalHelp scope (d@(TcDiag code sev (Some loc) msg (Some help) fix behind))
  | losesBound d =
    let called =
      findMap
        ((DeclBody _ body) => match pathTo loc body
          at :: call :: _ if isText (stripLocE at) => localName call
          _ => None)
        (bodiesAt loc scope.scByLine)
    match called
      Some f =>
        let note =
          "the text is written in this call, but the type `\{f}` has here does not keep which argument its row names: call a function by the name its signature is written for"
        TcDiag code sev (Some loc) msg (Some "\{help}; \{note}") fix behind
      None => d
literalHelp _ d = d

isText : Expr -> Bool
isText (ELit (LString _)) = True
isText _ = False

-- The name a call's function has, where a local binder gives it.
localName : Expr -> Option String
localName call =
  let hd = stripLocE (fst (spine call []))
  if isNone (globalName hd) then occurrenceName hd else None

-- Where the labels [soLabels] come from, as it is printed, the part of the reported
-- expression that is, where it is one (`partNaming`), and what refuses them there, where
-- the report's own text does not say.
data Source = Source {
  soLabels : List String,
  soFrom : String,
  soPart : Option Loc,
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
            soPart = partNaming origin at,
            soRefusedBy = refusedBy scope alone owner body at calls origin,
          })
    (bodiesAt loc scope.scByLine)

-- What to write where the function stored in a cell performs [labels] and the type of the
-- cell's functions does not have them.
cellNote : Scope -> Loc -> List String -> Option String
cellNote scope loc labels = findMap ((DeclBody _ body) => findMap storedIn (drop 1 (pathTo loc body))) (bodiesAt loc scope.scByLine)
  where
    storedIn call = match spine call []
      (hd, [cell, value]) if occurrenceName (stripLocE hd) == Some setRefName
        && isLambda (stripLocE value) =>
        map
          (c =>
            "`\{c}` holds functions whose type does not allow \{if length labels == 1 then "it" else "them"}: write `<\{joinWith ", " labels}>` in that type where `\{c}` is given it")
          (occurrenceName (stripLocE cell))
      _ => None
    isLambda (ELam _ _) = True
    isLambda _ = False

-- The place of [origin] in [at], where it is an argument of that call or a part of that
-- literal.  A report of a call read result first, or of a literal's parts once they are
-- joined, stands at the whole, and the part that brought the label is where to look.
partNaming : Origin -> Expr -> Option Loc
partNaming origin at = do
  place <- origin.orAt
  parts <- tail (valueParts at)
  found <- find (sameSpan place) parts
  Some found
  where
    sameSpan (Loc _ l c _ _) (Loc _ l2 c2 _ _) = l == l2 && c == c2

-- The places of the functions, arguments and members [e] is put together from, in source
-- order.  What a lambda, a block or a branch holds is no part of it.
valueParts : Expr -> List Loc
valueParts e = match members (stripLocE e)
  [] => option [] (at => [at]) (exprSpanLoc e)
  parts => flatMap valueParts parts

members : Expr -> List Expr
members (EApp f x) = [f, x]
members (EListLit es | EArrayLit es | ETuple es) = es
members (EAnnot e _ | EHeadAnnot e _) = [e]
members _ = []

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
  if omHasKey name scope.scSigned then None else omLookup name scope.scByName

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
    || any (e => e.reLabel == label) (rowEntries atoms)

rowsGiven : Mono -> List EffRow
rowsGiven t = match normalize t
  TFun _ row result => row :: rowsGiven result
  TApp f x => rowsGiven f ++ rowsGiven x
  TQual inner _ => rowsGiven inner
  TEff row => [row]
  TVar _ | TCon _ _ | TRigid _ | TAuth _ => []

-- ── a bound a local function loses ───────────────────────────────────────────

-- The errors [diags] of the module [decls], each refusal of a value as built outside a root
-- its caller chooses naming the local function that lost the bound, where one did.  The
-- result of a local function is text the check does not see
-- (`docs/spec/EFFECTS-SEMANTICS.md`, "An append is judged on the whole text its value
-- shows"), and the calls a local function makes to itself share one type.
--
-- A function refused at its own text is told of there alone: what its uses reach follows.
export
localFunctionHelps : List Decl -> List TcDiag -> List TcDiag
localFunctionHelps decls diags =
  if any (d => isNonEmptyL (rootsPassed d)) diags then
    let bodies = bodiesByLine (flatMap declBodies decls)
    let explained = map (localFunctionHelp bodies) diags
    let refused = filterMap refusedAtItself explained
    map fst (filter (not << followsFrom refused) explained)
  else
    diags

-- What an error says of the local function that lost a bound, and whether its place holds
-- that function's own text.
data Loss = Loss { loNote : String, loAtItself : Bool }

refusedAtItself : (TcDiag, Option Loss) -> Option String
refusedAtItself (_, Some loss)
  | loss.loAtItself = Some loss.loNote
refusedAtItself _ = None

followsFrom : List String -> (TcDiag, Option Loss) -> Bool
followsFrom refused (_, Some loss) =
  not loss.loAtItself && contains loss.loNote refused
followsFrom _ _ = False

rootsPassed : TcDiag -> List String
rootsPassed (TcDiag _ _ _ _ _ _ (TcPastRoots roots)) = roots
rootsPassed _ = []

localFunctionHelp : Map Int (List DeclBody) -> TcDiag -> (TcDiag, Option Loss)
localFunctionHelp bodies (d@(TcDiag code sev (Some loc) msg help fix behind)) =
  let roots = rootsPassed d
  let explained =
    findMap
      ((DeclBody _ body) => match pathTo loc body
        [] => None
        at :: _ => lossIn roots body at)
      (if isNonEmptyL roots then bodiesAt loc bodies else [])
  match explained
    None => (d, None)
    Some (loss, onlyLocal) =>
      let alone = pastRootHelp loss.loNote
      let said =
        if onlyLocal then
          alone
        else
          option alone (h => "\{loss.loNote}; \{h}") help
      (TcDiag code sev (Some loc) msg (Some said) fix behind, Some loss)
localFunctionHelp _ d = (d, None)

-- A function a body binds: each clause's parameters and body, and its written type.
data LocalFunction = LocalFunction {
  lfName : String,
  lfBinder : BinderId,
  lfClauses : List (List Pat, Expr),
  lfType : Option Ty,
}

-- What the place [at] of [body] says of the local function in it that lost the bound of one
-- of [roots], and whether nothing else there extends a root in a way that loses it.
lossIn : List String -> Expr -> Expr -> Option (Loss, Bool)
lossIn roots body at =
  let locals = filter (f => holds (usesBinder f.lfBinder) at) (localsIn body)
  let onlyLocal = not (holds (e => extendsRoot roots e == Some False) body)
  let loss f =
    map
      (note => (Loss { loNote = note, loAtItself = holdsText f at }, onlyLocal))
      (lossOf roots f)
  findMap loss locals

-- Whether the text of [f] is inside [at].
holdsText : LocalFunction -> Expr -> Bool
holdsText f at = match exprSpanLoc at
  None => False
  Some outer =>
    any
      ((_, body) =>
        option False (inner => locWithin outer inner) (exprSpanLoc body))
      f.lfClauses

lossOf : List String -> LocalFunction -> Option String
lossOf roots f = match findMap (movedRoot f) (rootParams f)
  Some r => Some (selfCallNote (writtenNames f.lfName) (writtenNames r))
  None =>
    let builds (ps, body) =
      let known = roots ++ flatMap patBoundNames ps
      holds (e => extendsRoot known e == Some True) body
    if isEmpty (rootParams f) && any builds f.lfClauses then
      Some (unreadResultNote (writtenNames f.lfName) (joinWith "`, `" roots))
    else
      None

-- The parameters whose authority the function's written type names, by position.
rootParams : LocalFunction -> List Int
rootParams f = option [] (go 0) f.lfType
  where
    go i (TyFun (TyNamed _ _ _) rest) = i :: go (i + 1) rest
    go i (TyFun _ rest) = go (i + 1) rest
    go i (TyConstrained _ t) = go i t
    go _ (TyCon _ _ _ | TyVar _ | TyApp _ _ | TyTuple _ | TyEffect _ _ _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _) =
      []

-- The name of the parameter at [i], where a call the function makes to itself gives it
-- another value.
movedRoot : LocalFunction -> Int -> Option String
movedRoot f i =
  findMap
    ((ps, body) => do
      param <- get i ps
      name <- head (patBoundNames param)
      let moves e = match spine e []
        (hd, args@(_ :: _)) if usesBinder f.lfBinder (stripLocE hd) =>
          option
            False
            (arg => occurrenceName (stripLocE arg) /= Some name)
            (get i args)
        _ => False
      if holds moves body then Some name else None)
    f.lfClauses

usesBinder : BinderId -> Expr -> Bool
usesBinder b (ERef _ (Local used) | EDictAt _ (Local used) _) = used == b
usesBinder _ _ = False

holds : (Expr -> Bool) -> Expr -> Bool
holds want e = want e || any (holds want) (childExprs e)

-- Whether [e], where it is an append to one of [names], stays under it: the text appended
-- begins with a `/`, and no text written there holds a `..`.
extendsRoot : List String -> Expr -> Option Bool
extendsRoot names e = match operands e
  first :: rest@(next :: _) => do
    name <- occurrenceName first
    if contains name names then
      Some (beginsWithSlash next && not (any hasDots rest))
    else
      None
  _ => None

beginsWithSlash : Expr -> Bool
beginsWithSlash (ELit (LString s)) = startsWith "/" s
beginsWithSlash _ = False

hasDots : Expr -> Bool
hasDots (ELit (LString s)) = S.contains ".." s
hasDots _ = False

-- The parts of an append in order, each part of an interpolation as it is written.  An
-- interpolation begins with a text, which may be empty.
operands : Expr -> List Expr
operands e = match stripLocE e
  EBinOp "++" a b _ => filter (not << isEmptyText) (appended a ++ appended b)
  _ => []

isEmptyText : Expr -> Bool
isEmptyText (ELit (LString "")) = True
isEmptyText _ = False

appended : Expr -> List Expr
appended e = match stripLocE e
  EBinOp "++" a b _ => appended a ++ appended b
  EAnnot inner _ => appended inner
  EApp f x if option
    False
    (S.endsWith "display")
    (occurrenceName (stripLocE f)) => appended x
  other => [other]

-- The functions [e] binds, at any depth.
localsIn : Expr -> List LocalFunction
localsIn e = boundHere e ++ flatMap localsIn (childExprs e)

boundHere : Expr -> List LocalFunction
boundHere (ELet _ _ (PVar name _ binder) rhs _) =
  option [] (f => [f]) (localFunction name binder [([], rhs)])
boundHere (EBlock stmts) =
  filterMap
    (stmt => match stmt
      DoLet _ _ (PVar name _ binder) rhs _ =>
        localFunction name binder [([], rhs)]
      _ => None)
    stmts
boundHere (ELetGroup binds _) =
  filterMap
    ((LetBind name clauses _ binder) =>
      localFunction name binder (map ((FunClause ps rhs) => (ps, rhs)) clauses))
    binds
boundHere _ = []

localFunction : String ->
  BinderId ->
  List (List Pat, Expr) ->
  Option LocalFunction
localFunction name binder [([], rhs)] =
  let (written, value) = match stripLocE rhs
    EAnnot inner ty => (Some ty, stripLocE inner)
    other => (None, other)
  match value
    ELam ps body => Some LocalFunction {
      lfName = name,
      lfBinder = binder,
      lfClauses = [(ps, body)],
      lfType = written,
    }
    _ => None
localFunction name binder clauses = Some LocalFunction {
  lfName = name,
  lfBinder = binder,
  lfClauses = clauses,
  lfType = None,
}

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
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "locWithin" false) (mem "pastRootHelp" false) (mem "selfCallNote" false) (mem "unreadResultNote" false) (mem "writtenNames" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "endsIn" false) (mem "occurrenceName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "TcDiag" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "locEq" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false) (mem "RowEntry" false) (mem "atomLabel" false) (mem "effrowLabels" false) (mem "rowEntries" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Lit" true) (mem "Loc" true) (mem "NameRef" true) (mem "Pat" true) (mem "Ty" true) (mem "patBoundNames" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "setRefName" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "get" false) (mem "head" false) (mem "partition" false) (mem "reverse" false) (mem "tail" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseAlias ("string") "S"))
(DTypeSig true "effectOriginHelps" (TyFun (TyFun (TyCon "Unit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "effectOriginHelps" ((PVar "typesOf") (PVar "decls") (PVar "diags")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "labelsReported") (EVar "d"))) (EApp (EVar "losesBound") (EVar "d"))))) (EVar "diags")) (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EVar "flatMap") (EVar "declBodies")) (EVar "decls"))) (DoLet false false (PVar "scope") (ERecordCreate "Scope" ((fa "scByLine" (EApp (EVar "bodiesByLine") (EVar "bodies"))) (fa "scByName" (EApp (EVar "bodiesByName") (EVar "bodies"))) (fa "scSigned" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "signedNames")) (EVar "decls"))) (EVar "omEmpty"))) (fa "scTypeOf" (EApp (EVar "typesOf") (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "map") (EBinOp ">>" (EApp (EVar "originHelp") (EVar "scope")) (EApp (EVar "literalHelp") (EVar "scope")))) (EVar "diags")))) (EVar "diags")))
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scByLine" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "DeclBody")))) (field "scByName" (TyApp (TyCon "OrdMap") (TyCon "Expr"))) (field "scSigned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scTypeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))) ())
(DTypeSig false "bodiesByLine" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "DeclBody")))))
(DFunDef false "bodiesByLine" ((PVar "bodies")) (ELetGroup ((lgb "held" (clause ((PVar "byLine") (PAs "here" (PCon "DeclBody" PWild (PVar "body")))) (EMatch (EApp (EVar "exprSpanLoc") (EVar "body")) (arm (PCon "None") () (EVar "byLine")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "first") PWild (PVar "last") PWild)) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "found") (PVar "line")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "line")) (EListLit (EVar "here"))) (EVar "found")))) (EVar "byLine")) (ERangeList (EVar "first") (EVar "last") true))))))) (EApp (EApp (EApp (EVar "fold") (EVar "held")) (EVar "M.empty")) (EApp (EVar "reverse") (EVar "bodies")))))
(DTypeSig false "bodiesAt" (TyFun (TyCon "Loc") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "DeclBody"))) (TyApp (TyCon "List") (TyCon "DeclBody")))))
(DFunDef false "bodiesAt" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild) (PVar "byLine")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "line")) (EVar "byLine")))
(DTypeSig false "bodiesByName" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyApp (TyCon "OrdMap") (TyCon "Expr"))))
(DFunDef false "bodiesByName" ((PVar "bodies")) (ELetGroup ((lgb "named" (clause ((PVar "byName") (PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EVar "owner") (arm (PCon "OwnerClause" (PVar "n") PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "body")) (EVar "byName"))) (arm (PCon "OwnerLetGroup" (PVar "n") PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "body")) (EVar "byName"))) (arm PWild () (EVar "byName")))))) (EApp (EApp (EApp (EVar "fold") (EVar "named")) (EVar "omEmpty")) (EApp (EVar "reverse") (EVar "bodies")))))
(DTypeSig false "signedNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "signedNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "signedNames") (EVar "d")))
(DFunDef false "signedNames" ((PCon "DTypeSig" PWild (PVar "name") PWild PWild)) (EListLit (EVar "name")))
(DFunDef false "signedNames" (PWild) (EListLit))
(DTypeSig false "labelsReported" (TyFun (TyCon "TcDiag") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "labelsReported" ((PCon "TcDiag" PWild PWild PWild PWild PWild PWild (PVar "behind"))) (EMatch (EVar "behind") (arm (PCon "TcRowLeak" (PVar "leak")) () (EApp (EApp (EVar "labelsBeyond") (EFieldAccess (EVar "leak") "rlPerformed")) (EFieldAccess (EVar "leak") "rlAllowed"))) (arm (PCon "TcRowsDiffer" (PVar "one") (PVar "other")) () (EBinOp "++" (EApp (EApp (EVar "labelsBeyond") (EVar "one")) (EVar "other")) (EApp (EApp (EVar "labelsBeyond") (EVar "other")) (EVar "one")))) (arm (POr (PCon "TcAlone") (PCon "TcClash" PWild) (PCon "TcPastRoots" PWild) (PCon "TcAlsoAt" PWild PWild)) () (EListLit))))
(DTypeSig false "labelsBeyond" (TyFun (TyApp (TyCon "List") (TyCon "RowEntry")) (TyFun (TyApp (TyCon "List") (TyCon "RowEntry")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "labelsBeyond" ((PVar "row") (PVar "allowed")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "reLabel"))) (EVar "allowed"))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EVar "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "l")) (EVar "held"))))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "reLabel"))) (EVar "row")))))))
(DTypeSig false "namesNoCause" (TyFun (TyCon "Behind") (TyCon "Bool")))
(DFunDef false "namesNoCause" ((PCon "TcRowLeak" (PVar "leak"))) (EBinOp "==" (EFieldAccess (EVar "leak") "rlWhy") (ELit (LString ""))))
(DFunDef false "namesNoCause" ((POr (PCon "TcAlone") (PCon "TcClash" PWild) (PCon "TcRowsDiffer" PWild PWild) (PCon "TcPastRoots" PWild) (PCon "TcAlsoAt" PWild PWild))) (EVar "False"))
(DData Private "Origin" () ((variant "Origin" (ConNamed (field "orName" (TyCon "String")) (field "orAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "orCall" (TyApp (TyCon "Option") (TyCon "Expr")))))) ())
(DTypeSig false "originHelp" (TyFun (TyCon "Scope") (TyFun (TyCon "TcDiag") (TyCon "TcDiag"))))
(DFunDef false "originHelp" ((PVar "scope") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind")))) (EBlock (DoLet false false (PVar "labels") (EApp (EVar "labelsReported") (EVar "d"))) (DoLet false false (PVar "alone") (EBinOp "&&" (EApp (EVar "isNone") (EVar "help")) (EApp (EVar "namesNoCause") (EVar "behind")))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EVar "sourceOf") (EVar "scope")) (EVar "loc")) (EVar "alone"))) (EVar "labels")) (arm (PList) () (EVar "d")) (arm (PVar "found") () (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "map") (EApp (EVar "sentence") (EApp (EVar "length") (EVar "labels")))) (EApp (EVar "bySource") (EVar "found")))) (DoLet false false (PVar "stored") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "n")) (EListLit (EVar "n")))) (EApp (EApp (EApp (EVar "cellNote") (EVar "scope")) (EVar "loc")) (EVar "labels")))) (DoLet false false (PVar "note") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EBinOp "++" (EVar "sources") (EVar "stored")))) (DoLet false false (PVar "both") (EApp (EApp (EApp (EVar "option") (EVar "note")) (ELam ((PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))) (EVar "help"))) (DoLet false false (PVar "parts") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "soPart"))) (EVar "found"))) (DoLet false false (PVar "place") (EMatch (EVar "parts") (arm (PCons (PCon "Some" (PVar "part")) (PVar "rest")) ((GBool (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "Some") (EVar "part"))))) (EVar "rest")))) (EVar "part")) (arm PWild () (EVar "loc")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "place"))) (EVar "msg")) (EApp (EVar "Some") (EVar "both"))) (EVar "fix")) (EVar "behind")))))))))
(DFunDef false "originHelp" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "losesBound" (TyFun (TyCon "TcDiag") (TyCon "Bool")))
(DFunDef false "losesBound" ((PCon "TcDiag" PWild PWild PWild PWild PWild PWild (PCon "TcRowLeak" (PVar "leak")))) (EBlock (DoLet false false (PVar "allowed") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "reLabel"))) (EFieldAccess (EVar "leak") "rlAllowed"))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "e")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "e") "reLabel")) (EVar "allowed")))) (EFieldAccess (EVar "leak") "rlPerformed")))))
(DFunDef false "losesBound" (PWild) (EVar "False"))
(DTypeSig false "literalHelp" (TyFun (TyCon "Scope") (TyFun (TyCon "TcDiag") (TyCon "TcDiag"))))
(DFunDef false "literalHelp" ((PVar "scope") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PCon "Some" (PVar "help")) (PVar "fix") (PVar "behind")))) (EIf (EApp (EVar "losesBound") (EVar "d")) (EBlock (DoLet false false (PVar "called") (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EMatch (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")) (arm (PCons (PVar "at") (PCons (PVar "call") PWild)) ((GBool (EApp (EVar "isText") (EApp (EVar "stripLocE") (EVar "at"))))) (EApp (EVar "localName") (EVar "call"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "bodiesAt") (EVar "loc")) (EFieldAccess (EVar "scope") "scByLine")))) (DoExpr (EMatch (EVar "called") (arm (PCon "Some" (PVar "f")) () (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "the text is written in this call, but the type `")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` has here does not keep which argument its row names: call a function by the name its signature is written for")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "loc"))) (EVar "msg")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "help"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))) (EVar "fix")) (EVar "behind"))))) (arm (PCon "None") () (EVar "d"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "literalHelp" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "isText" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isText" ((PCon "ELit" (PCon "LString" PWild))) (EVar "True"))
(DFunDef false "isText" (PWild) (EVar "False"))
(DTypeSig false "localName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "localName" ((PVar "call")) (EBlock (DoLet false false (PVar "hd") (EApp (EVar "stripLocE") (EApp (EVar "fst") (EApp (EApp (EVar "spine") (EVar "call")) (EListLit))))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EVar "globalName") (EVar "hd"))) (EApp (EVar "occurrenceName") (EVar "hd")) (EVar "None")))))
(DData Private "Source" () ((variant "Source" (ConNamed (field "soLabels" (TyApp (TyCon "List") (TyCon "String"))) (field "soFrom" (TyCon "String")) (field "soPart" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "soRefusedBy" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "sourceOf" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Source")))))))
(DFunDef false "sourceOf" ((PVar "scope") (PVar "loc") (PVar "alone") (PVar "label")) (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "at") (PVar "calls")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "originOn") (EVar "scope")) (EVar "label")) (EVar "at")) (EVar "calls"))) (ELam ((PVar "origin")) (EIf (EApp (EApp (EApp (EVar "namesItself") (EVar "scope")) (EVar "loc")) (EVar "origin")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Source" ((fa "soLabels" (EListLit (EVar "label"))) (fa "soFrom" (EApp (EApp (EApp (EVar "originName") (EVar "scope")) (EVar "label")) (EVar "origin"))) (fa "soPart" (EApp (EApp (EVar "partNaming") (EVar "origin")) (EVar "at"))) (fa "soRefusedBy" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refusedBy") (EVar "scope")) (EVar "alone")) (EVar "owner")) (EVar "body")) (EVar "at")) (EVar "calls")) (EVar "origin"))))))))))))) (EApp (EApp (EVar "bodiesAt") (EVar "loc")) (EFieldAccess (EVar "scope") "scByLine"))))
(DTypeSig false "cellNote" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "cellNote" ((PVar "scope") (PVar "loc") (PVar "labels")) (ELetGroup ((lgb "storedIn" (clause ((PVar "call")) (EMatch (EApp (EApp (EVar "spine") (EVar "call")) (EListLit)) (arm (PTuple (PVar "hd") (PList (PVar "cell") (PVar "value"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "hd"))) (EApp (EVar "Some") (EVar "setRefName"))) (EApp (EVar "isLambda") (EApp (EVar "stripLocE") (EVar "value")))))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` holds functions whose type does not allow "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EApp (EVar "length") (EVar "labels")) (ELit (LInt 1))) (ELit (LString "it")) (ELit (LString "them"))))) (ELit (LString ": write `<"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labels")))) (ELit (LString ">` in that type where `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` is given it"))))) (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "cell"))))) (arm PWild () (EVar "None"))))) (lgb "isLambda" (clause ((PCon "ELam" PWild PWild)) (EVar "True")) (clause (PWild) (EVar "False")))) (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EApp (EApp (EVar "findMap") (EVar "storedIn")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")))))) (EApp (EApp (EVar "bodiesAt") (EVar "loc")) (EFieldAccess (EVar "scope") "scByLine")))))
(DTypeSig false "partNaming" (TyFun (TyCon "Origin") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "partNaming" ((PVar "origin") (PVar "at")) (ELetGroup ((lgb "sameSpan" (clause ((PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) (PCon "Loc" PWild (PVar "l2") (PVar "c2") PWild PWild)) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "l2")) (EBinOp "==" (EVar "c") (EVar "c2")))))) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "origin") "orAt")) (ELam ((PVar "place")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tail") (EApp (EVar "valueParts") (EVar "at")))) (ELam ((PVar "parts")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (EApp (EVar "sameSpan") (EVar "place"))) (EVar "parts"))) (ELam ((PVar "found")) (EApp (EVar "Some") (EVar "found"))))))))))
(DTypeSig false "valueParts" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Loc"))))
(DFunDef false "valueParts" ((PVar "e")) (EMatch (EApp (EVar "members") (EApp (EVar "stripLocE") (EVar "e"))) (arm (PList) () (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "at")) (EListLit (EVar "at")))) (EApp (EVar "exprSpanLoc") (EVar "e")))) (arm (PVar "parts") () (EApp (EApp (EVar "flatMap") (EVar "valueParts")) (EVar "parts")))))
(DTypeSig false "members" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "members" ((PCon "EApp" (PVar "f") (PVar "x"))) (EListLit (EVar "f") (EVar "x")))
(DFunDef false "members" ((POr (PCon "EListLit" (PVar "es")) (PCon "EArrayLit" (PVar "es")) (PCon "ETuple" (PVar "es")))) (EVar "es"))
(DFunDef false "members" ((POr (PCon "EAnnot" (PVar "e") PWild) (PCon "EHeadAnnot" (PVar "e") PWild))) (EListLit (EVar "e")))
(DFunDef false "members" (PWild) (EListLit))
(DTypeSig false "bySource" (TyFun (TyApp (TyCon "List") (TyCon "Source")) (TyApp (TyCon "List") (TyCon "Source"))))
(DFunDef false "bySource" ((PList)) (EListLit))
(DFunDef false "bySource" ((PCons (PVar "s") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "same") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "o")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "o") "soFrom") (EFieldAccess (EVar "s") "soFrom")) (EBinOp "==" (EFieldAccess (EVar "o") "soRefusedBy") (EFieldAccess (EVar "s") "soRefusedBy"))))) (EVar "rest"))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "s") ((fa "soLabels" (EBinOp "++" (EFieldAccess (EVar "s") "soLabels") (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "soLabels"))) (EVar "same")))))) (EApp (EVar "bySource") (EVar "others"))))))
(DTypeSig false "sentence" (TyFun (TyCon "Int") (TyFun (TyCon "Source") (TyCon "String"))))
(DFunDef false "sentence" ((PVar "total") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "what") (PVar "comes") (PVar "them")) (EMatch (EFieldAccess (EVar "source") "soLabels") (arm (PList (PVar "label")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "`"))) (ELit (LString "comes")) (ELit (LString "it")))) (arm (PVar "labels") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "labels")) (EVar "total")) (EBinOp ">" (EVar "total") (ELit (LInt 3)))))) (ETuple (ELit (LString "these effects")) (ELit (LString "come")) (ELit (LString "them")))) (arm (PVar "labels") () (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`"))))) (EVar "labels"))) (ELit (LString "come")) (ELit (LString "them")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "comes"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "source") "soFrom"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "by")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EVar "by"))) (ELit (LString " does not allow "))) (EApp (EVar "$core.display") (EVar "them"))) (ELit (LString " there"))))) (EFieldAccess (EVar "source") "soRefusedBy")))) (ELit (LString ""))))))
(DTypeSig false "namesItself" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Origin") (TyCon "Bool")))))
(DFunDef false "namesItself" ((PVar "scope") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (PVar "origin")) (EMatch (EFieldAccess (EVar "origin") "orAt") (arm (PCon "Some" (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "==" (EVar "c") (EVar "col"))) (EApp (EVar "isNone") (EApp (EApp (EVar "bodyOf") (EVar "scope")) (EFieldAccess (EVar "origin") "orName"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "bodyOf" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "bodyOf" ((PVar "scope") (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "scope") "scSigned")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "scope") "scByName"))))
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
(DFunDef false "rowHas" ((PVar "label") (PVar "row")) (EBlock (DoLet false false (PVar "atoms") (EApp (EVar "effrowLabels") (EVar "row"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "a")) (EBinOp "==" (EApp (EVar "atomLabel") (EVar "a")) (EVar "label")))) (EVar "atoms")) (EApp (EApp (EVar "any") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "reLabel") (EVar "label")))) (EApp (EVar "rowEntries") (EVar "atoms")))))))
(DTypeSig false "rowsGiven" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "EffRow"))))
(DFunDef false "rowsGiven" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "::" (EVar "row") (EApp (EVar "rowsGiven") (EVar "result")))) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EBinOp "++" (EApp (EVar "rowsGiven") (EVar "f")) (EApp (EVar "rowsGiven") (EVar "x")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "rowsGiven") (EVar "inner"))) (arm (PCon "TEff" (PVar "row")) () (EListLit (EVar "row"))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig true "localFunctionHelps" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))
(DFunDef false "localFunctionHelps" ((PVar "decls") (PVar "diags")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EApp (EVar "isNonEmptyL") (EApp (EVar "rootsPassed") (EVar "d"))))) (EVar "diags")) (EBlock (DoLet false false (PVar "bodies") (EApp (EVar "bodiesByLine") (EApp (EApp (EVar "flatMap") (EVar "declBodies")) (EVar "decls")))) (DoLet false false (PVar "explained") (EApp (EApp (EVar "map") (EApp (EVar "localFunctionHelp") (EVar "bodies"))) (EVar "diags"))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "filterMap") (EVar "refusedAtItself")) (EVar "explained"))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EApp (EVar "followsFrom") (EVar "refused")))) (EVar "explained"))))) (EVar "diags")))
(DData Private "Loss" () ((variant "Loss" (ConNamed (field "loNote" (TyCon "String")) (field "loAtItself" (TyCon "Bool"))))) ())
(DTypeSig false "refusedAtItself" (TyFun (TyTuple (TyCon "TcDiag") (TyApp (TyCon "Option") (TyCon "Loss"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "refusedAtItself" ((PTuple PWild (PCon "Some" (PVar "loss")))) (EIf (EFieldAccess (EVar "loss") "loAtItself") (EApp (EVar "Some") (EFieldAccess (EVar "loss") "loNote")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refusedAtItself" (PWild) (EVar "None"))
(DTypeSig false "followsFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "TcDiag") (TyApp (TyCon "Option") (TyCon "Loss"))) (TyCon "Bool"))))
(DFunDef false "followsFrom" ((PVar "refused") (PTuple PWild (PCon "Some" (PVar "loss")))) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "loss") "loAtItself")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "loss") "loNote")) (EVar "refused"))))
(DFunDef false "followsFrom" (PWild PWild) (EVar "False"))
(DTypeSig false "rootsPassed" (TyFun (TyCon "TcDiag") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rootsPassed" ((PCon "TcDiag" PWild PWild PWild PWild PWild PWild (PCon "TcPastRoots" (PVar "roots")))) (EVar "roots"))
(DFunDef false "rootsPassed" (PWild) (EListLit))
(DTypeSig false "localFunctionHelp" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "DeclBody"))) (TyFun (TyCon "TcDiag") (TyTuple (TyCon "TcDiag") (TyApp (TyCon "Option") (TyCon "Loss"))))))
(DFunDef false "localFunctionHelp" ((PVar "bodies") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind")))) (EBlock (DoLet false false (PVar "roots") (EApp (EVar "rootsPassed") (EVar "d"))) (DoLet false false (PVar "explained") (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EMatch (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "at") PWild) () (EApp (EApp (EApp (EVar "lossIn") (EVar "roots")) (EVar "body")) (EVar "at")))))) (EIf (EApp (EVar "isNonEmptyL") (EVar "roots")) (EApp (EApp (EVar "bodiesAt") (EVar "loc")) (EVar "bodies")) (EListLit)))) (DoExpr (EMatch (EVar "explained") (arm (PCon "None") () (ETuple (EVar "d") (EVar "None"))) (arm (PCon "Some" (PTuple (PVar "loss") (PVar "onlyLocal"))) () (EBlock (DoLet false false (PVar "alone") (EApp (EVar "pastRootHelp") (EFieldAccess (EVar "loss") "loNote"))) (DoLet false false (PVar "said") (EIf (EVar "onlyLocal") (EVar "alone") (EApp (EApp (EApp (EVar "option") (EVar "alone")) (ELam ((PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "loss") "loNote"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString ""))))) (EVar "help")))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "loc"))) (EVar "msg")) (EApp (EVar "Some") (EVar "said"))) (EVar "fix")) (EVar "behind")) (EApp (EVar "Some") (EVar "loss"))))))))))
(DFunDef false "localFunctionHelp" (PWild (PVar "d")) (ETuple (EVar "d") (EVar "None")))
(DData Private "LocalFunction" () ((variant "LocalFunction" (ConNamed (field "lfName" (TyCon "String")) (field "lfBinder" (TyCon "BinderId")) (field "lfClauses" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (field "lfType" (TyApp (TyCon "Option") (TyCon "Ty")))))) ())
(DTypeSig false "lossIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Loss") (TyCon "Bool")))))))
(DFunDef false "lossIn" ((PVar "roots") (PVar "body") (PVar "at")) (EBlock (DoLet false false (PVar "locals") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EApp (EVar "holds") (EApp (EVar "usesBinder") (EFieldAccess (EVar "f") "lfBinder"))) (EVar "at")))) (EApp (EVar "localsIn") (EVar "body")))) (DoLet false false (PVar "onlyLocal") (EApp (EVar "not") (EApp (EApp (EVar "holds") (ELam ((PVar "e")) (EBinOp "==" (EApp (EApp (EVar "extendsRoot") (EVar "roots")) (EVar "e")) (EApp (EVar "Some") (EVar "False"))))) (EVar "body")))) (DoLet false true (PVar "loss") (ELam ((PVar "f")) (EApp (EApp (EVar "map") (ELam ((PVar "note")) (ETuple (ERecordCreate "Loss" ((fa "loNote" (EVar "note")) (fa "loAtItself" (EApp (EApp (EVar "holdsText") (EVar "f")) (EVar "at"))))) (EVar "onlyLocal")))) (EApp (EApp (EVar "lossOf") (EVar "roots")) (EVar "f"))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "loss")) (EVar "locals")))))
(DTypeSig false "holdsText" (TyFun (TyCon "LocalFunction") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "holdsText" ((PVar "f") (PVar "at")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "at")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "outer")) () (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "body"))) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "inner")) (EApp (EApp (EVar "locWithin") (EVar "outer")) (EVar "inner")))) (EApp (EVar "exprSpanLoc") (EVar "body"))))) (EFieldAccess (EVar "f") "lfClauses")))))
(DTypeSig false "lossOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LocalFunction") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lossOf" ((PVar "roots") (PVar "f")) (EMatch (EApp (EApp (EVar "findMap") (EApp (EVar "movedRoot") (EVar "f"))) (EApp (EVar "rootParams") (EVar "f"))) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EApp (EApp (EVar "selfCallNote") (EApp (EVar "writtenNames") (EFieldAccess (EVar "f") "lfName"))) (EApp (EVar "writtenNames") (EVar "r"))))) (arm (PCon "None") () (EBlock (DoLet false true (PVar "builds") (ELam ((PTuple (PVar "ps") (PVar "body"))) (EBlock (DoLet false false (PVar "known") (EBinOp "++" (EVar "roots") (EApp (EApp (EVar "flatMap") (EVar "patBoundNames")) (EVar "ps")))) (DoExpr (EApp (EApp (EVar "holds") (ELam ((PVar "e")) (EBinOp "==" (EApp (EApp (EVar "extendsRoot") (EVar "known")) (EVar "e")) (EApp (EVar "Some") (EVar "True"))))) (EVar "body")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EApp (EVar "rootParams") (EVar "f"))) (EApp (EApp (EVar "any") (EVar "builds")) (EFieldAccess (EVar "f") "lfClauses"))) (EApp (EVar "Some") (EApp (EApp (EVar "unreadResultNote") (EApp (EVar "writtenNames") (EFieldAccess (EVar "f") "lfName"))) (EApp (EApp (EVar "joinWith") (ELit (LString "`, `"))) (EVar "roots")))) (EVar "None")))))))
(DTypeSig false "rootParams" (TyFun (TyCon "LocalFunction") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "rootParams" ((PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PCon "TyFun" (PCon "TyNamed" PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))) (clause ((PVar "i") (PCon "TyFun" PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "i") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "go") (EVar "i")) (EVar "t"))) (clause (PWild (POr (PCon "TyCon" PWild PWild PWild) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit)))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "go") (ELit (LInt 0)))) (EFieldAccess (EVar "f") "lfType"))))
(DTypeSig false "movedRoot" (TyFun (TyCon "LocalFunction") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "movedRoot" ((PVar "f") (PVar "i")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "ps"))) (ELam ((PVar "param")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EVar "patBoundNames") (EVar "param")))) (ELam ((PVar "name")) (ELet false (PVar "moves") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "spine") (EVar "e")) (EListLit)) (arm (PTuple (PVar "hd") (PAs "args" (PCons PWild PWild))) ((GBool (EApp (EApp (EVar "usesBinder") (EFieldAccess (EVar "f") "lfBinder")) (EApp (EVar "stripLocE") (EVar "hd"))))) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "arg")) (EBinOp "/=" (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "arg"))) (EApp (EVar "Some") (EVar "name"))))) (EApp (EApp (EVar "get") (EVar "i")) (EVar "args")))) (arm PWild () (EVar "False")))) (EIf (EApp (EApp (EVar "holds") (EVar "moves")) (EVar "body")) (EApp (EVar "Some") (EVar "name")) (EVar "None"))))))))) (EFieldAccess (EVar "f") "lfClauses")))
(DTypeSig false "usesBinder" (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "usesBinder" ((PVar "b") (POr (PCon "ERef" PWild (PCon "Local" (PVar "used"))) (PCon "EDictAt" PWild (PCon "Local" (PVar "used")) PWild))) (EBinOp "==" (EVar "used") (EVar "b")))
(DFunDef false "usesBinder" (PWild PWild) (EVar "False"))
(DTypeSig false "holds" (TyFun (TyFun (TyCon "Expr") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "holds" ((PVar "want") (PVar "e")) (EBinOp "||" (EApp (EVar "want") (EVar "e")) (EApp (EApp (EVar "any") (EApp (EVar "holds") (EVar "want"))) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "extendsRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "extendsRoot" ((PVar "names") (PVar "e")) (EMatch (EApp (EVar "operands") (EVar "e")) (arm (PCons (PVar "first") (PAs "rest" (PCons (PVar "next") PWild))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "occurrenceName") (EVar "first"))) (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "names")) (EApp (EVar "Some") (EBinOp "&&" (EApp (EVar "beginsWithSlash") (EVar "next")) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "hasDots")) (EVar "rest"))))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "beginsWithSlash" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "beginsWithSlash" ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "s")))
(DFunDef false "beginsWithSlash" (PWild) (EVar "False"))
(DTypeSig false "hasDots" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "hasDots" ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EApp (EVar "S.contains") (ELit (LString ".."))) (EVar "s")))
(DFunDef false "hasDots" (PWild) (EVar "False"))
(DTypeSig false "operands" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "operands" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "++")) (PVar "a") (PVar "b") PWild) () (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isEmptyText"))) (EBinOp "++" (EApp (EVar "appended") (EVar "a")) (EApp (EVar "appended") (EVar "b"))))) (arm PWild () (EListLit))))
(DTypeSig false "isEmptyText" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isEmptyText" ((PCon "ELit" (PCon "LString" (PLit (LString ""))))) (EVar "True"))
(DFunDef false "isEmptyText" (PWild) (EVar "False"))
(DTypeSig false "appended" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "appended" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "++")) (PVar "a") (PVar "b") PWild) () (EBinOp "++" (EApp (EVar "appended") (EVar "a")) (EApp (EVar "appended") (EVar "b")))) (arm (PCon "EAnnot" (PVar "inner") PWild) () (EApp (EVar "appended") (EVar "inner"))) (arm (PCon "EApp" (PVar "f") (PVar "x")) ((GBool (EApp (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "S.endsWith") (ELit (LString "display")))) (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "f")))))) (EApp (EVar "appended") (EVar "x"))) (arm (PVar "other") () (EListLit (EVar "other")))))
(DTypeSig false "localsIn" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "LocalFunction"))))
(DFunDef false "localsIn" ((PVar "e")) (EBinOp "++" (EApp (EVar "boundHere") (EVar "e")) (EApp (EApp (EVar "flatMap") (EVar "localsIn")) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "boundHere" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "LocalFunction"))))
(DFunDef false "boundHere" ((PCon "ELet" PWild PWild (PCon "PVar" (PVar "name") PWild (PVar "binder")) (PVar "rhs") PWild)) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "f")) (EListLit (EVar "f")))) (EApp (EApp (EApp (EVar "localFunction") (EVar "name")) (EVar "binder")) (EListLit (ETuple (EListLit) (EVar "rhs"))))))
(DFunDef false "boundHere" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "stmt")) (EMatch (EVar "stmt") (arm (PCon "DoLet" PWild PWild (PCon "PVar" (PVar "name") PWild (PVar "binder")) (PVar "rhs") PWild) () (EApp (EApp (EApp (EVar "localFunction") (EVar "name")) (EVar "binder")) (EListLit (ETuple (EListLit) (EVar "rhs"))))) (arm PWild () (EVar "None"))))) (EVar "stmts")))
(DFunDef false "boundHere" ((PCon "ELetGroup" (PVar "binds") PWild)) (EApp (EApp (EVar "filterMap") (ELam ((PCon "LetBind" (PVar "name") (PVar "clauses") PWild (PVar "binder"))) (EApp (EApp (EApp (EVar "localFunction") (EVar "name")) (EVar "binder")) (EApp (EApp (EVar "map") (ELam ((PCon "FunClause" (PVar "ps") (PVar "rhs"))) (ETuple (EVar "ps") (EVar "rhs")))) (EVar "clauses"))))) (EVar "binds")))
(DFunDef false "boundHere" (PWild) (EListLit))
(DTypeSig false "localFunction" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "Option") (TyCon "LocalFunction"))))))
(DFunDef false "localFunction" ((PVar "name") (PVar "binder") (PList (PTuple (PList) (PVar "rhs")))) (EBlock (DoLet false false (PTuple (PVar "written") (PVar "value")) (EMatch (EApp (EVar "stripLocE") (EVar "rhs")) (arm (PCon "EAnnot" (PVar "inner") (PVar "ty")) () (ETuple (EApp (EVar "Some") (EVar "ty")) (EApp (EVar "stripLocE") (EVar "inner")))) (arm (PVar "other") () (ETuple (EVar "None") (EVar "other"))))) (DoExpr (EMatch (EVar "value") (arm (PCon "ELam" (PVar "ps") (PVar "body")) () (EApp (EVar "Some") (ERecordCreate "LocalFunction" ((fa "lfName" (EVar "name")) (fa "lfBinder" (EVar "binder")) (fa "lfClauses" (EListLit (ETuple (EVar "ps") (EVar "body")))) (fa "lfType" (EVar "written")))))) (arm PWild () (EVar "None"))))))
(DFunDef false "localFunction" ((PVar "name") (PVar "binder") (PVar "clauses")) (EApp (EVar "Some") (ERecordCreate "LocalFunction" ((fa "lfName" (EVar "name")) (fa "lfBinder" (EVar "binder")) (fa "lfClauses" (EVar "clauses")) (fa "lfType" (EVar "None"))))))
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
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "locWithin" false) (mem "pastRootHelp" false) (mem "selfCallNote" false) (mem "unreadResultNote" false) (mem "writtenNames" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "endsIn" false) (mem "occurrenceName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "TcDiag" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "locEq" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false) (mem "RowEntry" false) (mem "atomLabel" false) (mem "effrowLabels" false) (mem "rowEntries" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Lit" true) (mem "Loc" true) (mem "NameRef" true) (mem "Pat" true) (mem "Ty" true) (mem "patBoundNames" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "setRefName" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "get" false) (mem "head" false) (mem "partition" false) (mem "reverse" false) (mem "tail" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseAlias ("string") "S"))
(DTypeSig true "effectOriginHelps" (TyFun (TyFun (TyCon "Unit") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "effectOriginHelps" ((PVar "typesOf") (PVar "decls") (PVar "diags")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "labelsReported") (EVar "d"))) (EApp (EVar "losesBound") (EVar "d"))))) (EVar "diags")) (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EDictApp "flatMap") (EVar "declBodies")) (EVar "decls"))) (DoLet false false (PVar "scope") (ERecordCreate "Scope" ((fa "scByLine" (EApp (EVar "bodiesByLine") (EVar "bodies"))) (fa "scByName" (EApp (EVar "bodiesByName") (EVar "bodies"))) (fa "scSigned" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "signedNames")) (EVar "decls"))) (EVar "omEmpty"))) (fa "scTypeOf" (EApp (EVar "typesOf") (ELit LUnit)))))) (DoExpr (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EApp (EVar "originHelp") (EVar "scope")) (EApp (EVar "literalHelp") (EVar "scope")))) (EVar "diags")))) (EVar "diags")))
(DData Private "Scope" () ((variant "Scope" (ConNamed (field "scByLine" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "DeclBody")))) (field "scByName" (TyApp (TyCon "OrdMap") (TyCon "Expr"))) (field "scSigned" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "scTypeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))) ())
(DTypeSig false "bodiesByLine" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "DeclBody")))))
(DFunDef false "bodiesByLine" ((PVar "bodies")) (ELetGroup ((lgb "held" (clause ((PVar "byLine") (PAs "here" (PCon "DeclBody" PWild (PVar "body")))) (EMatch (EApp (EVar "exprSpanLoc") (EVar "body")) (arm (PCon "None") () (EVar "byLine")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "first") PWild (PVar "last") PWild)) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "found") (PVar "line")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "line")) (EListLit (EVar "here"))) (EVar "found")))) (EVar "byLine")) (ERangeList (EVar "first") (EVar "last") true))))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "held")) (EVar "M.empty")) (EApp (EVar "reverse") (EVar "bodies")))))
(DTypeSig false "bodiesAt" (TyFun (TyCon "Loc") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "DeclBody"))) (TyApp (TyCon "List") (TyCon "DeclBody")))))
(DFunDef false "bodiesAt" ((PCon "Loc" PWild (PVar "line") PWild PWild PWild) (PVar "byLine")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "line")) (EVar "byLine")))
(DTypeSig false "bodiesByName" (TyFun (TyApp (TyCon "List") (TyCon "DeclBody")) (TyApp (TyCon "OrdMap") (TyCon "Expr"))))
(DFunDef false "bodiesByName" ((PVar "bodies")) (ELetGroup ((lgb "named" (clause ((PVar "byName") (PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EVar "owner") (arm (PCon "OwnerClause" (PVar "n") PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "body")) (EVar "byName"))) (arm (PCon "OwnerLetGroup" (PVar "n") PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "body")) (EVar "byName"))) (arm PWild () (EVar "byName")))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "named")) (EVar "omEmpty")) (EApp (EVar "reverse") (EVar "bodies")))))
(DTypeSig false "signedNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "signedNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "signedNames") (EVar "d")))
(DFunDef false "signedNames" ((PCon "DTypeSig" PWild (PVar "name") PWild PWild)) (EListLit (EVar "name")))
(DFunDef false "signedNames" (PWild) (EListLit))
(DTypeSig false "labelsReported" (TyFun (TyCon "TcDiag") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "labelsReported" ((PCon "TcDiag" PWild PWild PWild PWild PWild PWild (PVar "behind"))) (EMatch (EVar "behind") (arm (PCon "TcRowLeak" (PVar "leak")) () (EApp (EApp (EVar "labelsBeyond") (EFieldAccess (EVar "leak") "rlPerformed")) (EFieldAccess (EVar "leak") "rlAllowed"))) (arm (PCon "TcRowsDiffer" (PVar "one") (PVar "other")) () (EBinOp "++" (EApp (EApp (EVar "labelsBeyond") (EVar "one")) (EVar "other")) (EApp (EApp (EVar "labelsBeyond") (EVar "other")) (EVar "one")))) (arm (POr (PCon "TcAlone") (PCon "TcClash" PWild) (PCon "TcPastRoots" PWild) (PCon "TcAlsoAt" PWild PWild)) () (EListLit))))
(DTypeSig false "labelsBeyond" (TyFun (TyApp (TyCon "List") (TyCon "RowEntry")) (TyFun (TyApp (TyCon "List") (TyCon "RowEntry")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "labelsBeyond" ((PVar "row") (PVar "allowed")) (EBlock (DoLet false false (PVar "held") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "reLabel"))) (EVar "allowed"))) (DoExpr (EApp (EVar "unique") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "l")) (EVar "held"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "reLabel"))) (EVar "row")))))))
(DTypeSig false "namesNoCause" (TyFun (TyCon "Behind") (TyCon "Bool")))
(DFunDef false "namesNoCause" ((PCon "TcRowLeak" (PVar "leak"))) (EBinOp "==" (EFieldAccess (EVar "leak") "rlWhy") (ELit (LString ""))))
(DFunDef false "namesNoCause" ((POr (PCon "TcAlone") (PCon "TcClash" PWild) (PCon "TcRowsDiffer" PWild PWild) (PCon "TcPastRoots" PWild) (PCon "TcAlsoAt" PWild PWild))) (EVar "False"))
(DData Private "Origin" () ((variant "Origin" (ConNamed (field "orName" (TyCon "String")) (field "orAt" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "orCall" (TyApp (TyCon "Option") (TyCon "Expr")))))) ())
(DTypeSig false "originHelp" (TyFun (TyCon "Scope") (TyFun (TyCon "TcDiag") (TyCon "TcDiag"))))
(DFunDef false "originHelp" ((PVar "scope") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind")))) (EBlock (DoLet false false (PVar "labels") (EApp (EVar "labelsReported") (EVar "d"))) (DoLet false false (PVar "alone") (EBinOp "&&" (EApp (EVar "isNone") (EVar "help")) (EApp (EVar "namesNoCause") (EVar "behind")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EVar "sourceOf") (EVar "scope")) (EVar "loc")) (EVar "alone"))) (EVar "labels")) (arm (PList) () (EVar "d")) (arm (PVar "found") () (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EMethodRef "map") (EApp (EVar "sentence") (EApp (EMethodRef "length") (EVar "labels")))) (EApp (EVar "bySource") (EVar "found")))) (DoLet false false (PVar "stored") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "n")) (EListLit (EVar "n")))) (EApp (EApp (EApp (EVar "cellNote") (EVar "scope")) (EVar "loc")) (EVar "labels")))) (DoLet false false (PVar "note") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EBinOp "++" (EVar "sources") (EVar "stored")))) (DoLet false false (PVar "both") (EApp (EApp (EApp (EVar "option") (EVar "note")) (ELam ((PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))) (EVar "help"))) (DoLet false false (PVar "parts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "soPart"))) (EVar "found"))) (DoLet false false (PVar "place") (EMatch (EVar "parts") (arm (PCons (PCon "Some" (PVar "part")) (PVar "rest")) ((GBool (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "Some") (EVar "part"))))) (EVar "rest")))) (EVar "part")) (arm PWild () (EVar "loc")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "place"))) (EVar "msg")) (EApp (EVar "Some") (EVar "both"))) (EVar "fix")) (EVar "behind")))))))))
(DFunDef false "originHelp" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "losesBound" (TyFun (TyCon "TcDiag") (TyCon "Bool")))
(DFunDef false "losesBound" ((PCon "TcDiag" PWild PWild PWild PWild PWild PWild (PCon "TcRowLeak" (PVar "leak")))) (EBlock (DoLet false false (PVar "allowed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "reLabel"))) (EFieldAccess (EVar "leak") "rlAllowed"))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "e")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "e") "reLabel")) (EVar "allowed")))) (EFieldAccess (EVar "leak") "rlPerformed")))))
(DFunDef false "losesBound" (PWild) (EVar "False"))
(DTypeSig false "literalHelp" (TyFun (TyCon "Scope") (TyFun (TyCon "TcDiag") (TyCon "TcDiag"))))
(DFunDef false "literalHelp" ((PVar "scope") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PCon "Some" (PVar "help")) (PVar "fix") (PVar "behind")))) (EIf (EApp (EVar "losesBound") (EVar "d")) (EBlock (DoLet false false (PVar "called") (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EMatch (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")) (arm (PCons (PVar "at") (PCons (PVar "call") PWild)) ((GBool (EApp (EVar "isText") (EApp (EVar "stripLocE") (EVar "at"))))) (EApp (EVar "localName") (EVar "call"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "bodiesAt") (EVar "loc")) (EFieldAccess (EVar "scope") "scByLine")))) (DoExpr (EMatch (EVar "called") (arm (PCon "Some" (PVar "f")) () (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "the text is written in this call, but the type `")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` has here does not keep which argument its row names: call a function by the name its signature is written for")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "loc"))) (EVar "msg")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "help"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))))) (EVar "fix")) (EVar "behind"))))) (arm (PCon "None") () (EVar "d"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "literalHelp" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "isText" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isText" ((PCon "ELit" (PCon "LString" PWild))) (EVar "True"))
(DFunDef false "isText" (PWild) (EVar "False"))
(DTypeSig false "localName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "localName" ((PVar "call")) (EBlock (DoLet false false (PVar "hd") (EApp (EVar "stripLocE") (EApp (EVar "fst") (EApp (EApp (EVar "spine") (EVar "call")) (EListLit))))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EVar "globalName") (EVar "hd"))) (EApp (EVar "occurrenceName") (EVar "hd")) (EVar "None")))))
(DData Private "Source" () ((variant "Source" (ConNamed (field "soLabels" (TyApp (TyCon "List") (TyCon "String"))) (field "soFrom" (TyCon "String")) (field "soPart" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "soRefusedBy" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "sourceOf" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Source")))))))
(DFunDef false "sourceOf" ((PVar "scope") (PVar "loc") (PVar "alone") (PVar "label")) (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "at") (PVar "calls")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "originOn") (EVar "scope")) (EVar "label")) (EVar "at")) (EVar "calls"))) (ELam ((PVar "origin")) (EIf (EApp (EApp (EApp (EVar "namesItself") (EVar "scope")) (EVar "loc")) (EVar "origin")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Source" ((fa "soLabels" (EListLit (EVar "label"))) (fa "soFrom" (EApp (EApp (EApp (EVar "originName") (EVar "scope")) (EVar "label")) (EVar "origin"))) (fa "soPart" (EApp (EApp (EVar "partNaming") (EVar "origin")) (EVar "at"))) (fa "soRefusedBy" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refusedBy") (EVar "scope")) (EVar "alone")) (EVar "owner")) (EVar "body")) (EVar "at")) (EVar "calls")) (EVar "origin"))))))))))))) (EApp (EApp (EVar "bodiesAt") (EVar "loc")) (EFieldAccess (EVar "scope") "scByLine"))))
(DTypeSig false "cellNote" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "cellNote" ((PVar "scope") (PVar "loc") (PVar "labels")) (ELetGroup ((lgb "storedIn" (clause ((PVar "call")) (EMatch (EApp (EApp (EVar "spine") (EVar "call")) (EListLit)) (arm (PTuple (PVar "hd") (PList (PVar "cell") (PVar "value"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "hd"))) (EApp (EVar "Some") (EVar "setRefName"))) (EApp (EVar "isLambda") (EApp (EVar "stripLocE") (EVar "value")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` holds functions whose type does not allow "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "labels")) (ELit (LInt 1))) (ELit (LString "it")) (ELit (LString "them"))))) (ELit (LString ": write `<"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "labels")))) (ELit (LString ">` in that type where `"))) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString "` is given it"))))) (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "cell"))))) (arm PWild () (EVar "None"))))) (lgb "isLambda" (clause ((PCon "ELam" PWild PWild)) (EVar "True")) (clause (PWild) (EVar "False")))) (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EApp (EApp (EVar "findMap") (EVar "storedIn")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")))))) (EApp (EApp (EVar "bodiesAt") (EVar "loc")) (EFieldAccess (EVar "scope") "scByLine")))))
(DTypeSig false "partNaming" (TyFun (TyCon "Origin") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "partNaming" ((PVar "origin") (PVar "at")) (ELetGroup ((lgb "sameSpan" (clause ((PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) (PCon "Loc" PWild (PVar "l2") (PVar "c2") PWild PWild)) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "l2")) (EBinOp "==" (EVar "c") (EVar "c2")))))) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "origin") "orAt")) (ELam ((PVar "place")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tail") (EApp (EVar "valueParts") (EVar "at")))) (ELam ((PVar "parts")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (EApp (EVar "sameSpan") (EVar "place"))) (EVar "parts"))) (ELam ((PVar "found")) (EApp (EVar "Some") (EVar "found"))))))))))
(DTypeSig false "valueParts" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Loc"))))
(DFunDef false "valueParts" ((PVar "e")) (EMatch (EApp (EVar "members") (EApp (EVar "stripLocE") (EVar "e"))) (arm (PList) () (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "at")) (EListLit (EVar "at")))) (EApp (EVar "exprSpanLoc") (EVar "e")))) (arm (PVar "parts") () (EApp (EApp (EDictApp "flatMap") (EVar "valueParts")) (EVar "parts")))))
(DTypeSig false "members" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "members" ((PCon "EApp" (PVar "f") (PVar "x"))) (EListLit (EVar "f") (EVar "x")))
(DFunDef false "members" ((POr (PCon "EListLit" (PVar "es")) (PCon "EArrayLit" (PVar "es")) (PCon "ETuple" (PVar "es")))) (EVar "es"))
(DFunDef false "members" ((POr (PCon "EAnnot" (PVar "e") PWild) (PCon "EHeadAnnot" (PVar "e") PWild))) (EListLit (EVar "e")))
(DFunDef false "members" (PWild) (EListLit))
(DTypeSig false "bySource" (TyFun (TyApp (TyCon "List") (TyCon "Source")) (TyApp (TyCon "List") (TyCon "Source"))))
(DFunDef false "bySource" ((PList)) (EListLit))
(DFunDef false "bySource" ((PCons (PVar "s") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "same") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "o")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "o") "soFrom") (EFieldAccess (EVar "s") "soFrom")) (EBinOp "==" (EFieldAccess (EVar "o") "soRefusedBy") (EFieldAccess (EVar "s") "soRefusedBy"))))) (EVar "rest"))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "s") ((fa "soLabels" (EBinOp "++" (EFieldAccess (EVar "s") "soLabels") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "soLabels"))) (EVar "same")))))) (EApp (EVar "bySource") (EVar "others"))))))
(DTypeSig false "sentence" (TyFun (TyCon "Int") (TyFun (TyCon "Source") (TyCon "String"))))
(DFunDef false "sentence" ((PVar "total") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "what") (PVar "comes") (PVar "them")) (EMatch (EFieldAccess (EVar "source") "soLabels") (arm (PList (PVar "label")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "`"))) (ELit (LString "comes")) (ELit (LString "it")))) (arm (PVar "labels") ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "labels")) (EVar "total")) (EBinOp ">" (EVar "total") (ELit (LInt 3)))))) (ETuple (ELit (LString "these effects")) (ELit (LString "come")) (ELit (LString "them")))) (arm (PVar "labels") () (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "`"))))) (EVar "labels"))) (ELit (LString "come")) (ELit (LString "them")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "comes"))) (ELit (LString " from "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "source") "soFrom"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "by")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EVar "by"))) (ELit (LString " does not allow "))) (EApp (EVar "$core.display") (EVar "them"))) (ELit (LString " there"))))) (EFieldAccess (EVar "source") "soRefusedBy")))) (ELit (LString ""))))))
(DTypeSig false "namesItself" (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyCon "Origin") (TyCon "Bool")))))
(DFunDef false "namesItself" ((PVar "scope") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (PVar "origin")) (EMatch (EFieldAccess (EVar "origin") "orAt") (arm (PCon "Some" (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "line")) (EBinOp "==" (EVar "c") (EVar "col"))) (EApp (EVar "isNone") (EApp (EApp (EVar "bodyOf") (EVar "scope")) (EFieldAccess (EVar "origin") "orName"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "bodyOf" (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Expr")))))
(DFunDef false "bodyOf" ((PVar "scope") (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "scope") "scSigned")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "scope") "scByName"))))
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
(DFunDef false "rowHas" ((PVar "label") (PVar "row")) (EBlock (DoLet false false (PVar "atoms") (EApp (EVar "effrowLabels") (EVar "row"))) (DoExpr (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "a")) (EBinOp "==" (EApp (EVar "atomLabel") (EVar "a")) (EVar "label")))) (EVar "atoms")) (EApp (EApp (EDictApp "any") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "reLabel") (EVar "label")))) (EApp (EVar "rowEntries") (EVar "atoms")))))))
(DTypeSig false "rowsGiven" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "EffRow"))))
(DFunDef false "rowsGiven" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "::" (EVar "row") (EApp (EVar "rowsGiven") (EVar "result")))) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EBinOp "++" (EApp (EVar "rowsGiven") (EVar "f")) (EApp (EVar "rowsGiven") (EVar "x")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "rowsGiven") (EVar "inner"))) (arm (PCon "TEff" (PVar "row")) () (EListLit (EVar "row"))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig true "localFunctionHelps" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))
(DFunDef false "localFunctionHelps" ((PVar "decls") (PVar "diags")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EApp (EVar "isNonEmptyL") (EApp (EVar "rootsPassed") (EVar "d"))))) (EVar "diags")) (EBlock (DoLet false false (PVar "bodies") (EApp (EVar "bodiesByLine") (EApp (EApp (EDictApp "flatMap") (EVar "declBodies")) (EVar "decls")))) (DoLet false false (PVar "explained") (EApp (EApp (EMethodRef "map") (EApp (EVar "localFunctionHelp") (EVar "bodies"))) (EVar "diags"))) (DoLet false false (PVar "refused") (EApp (EApp (EMethodRef "filterMap") (EVar "refusedAtItself")) (EVar "explained"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EApp (EVar "followsFrom") (EVar "refused")))) (EVar "explained"))))) (EVar "diags")))
(DData Private "Loss" () ((variant "Loss" (ConNamed (field "loNote" (TyCon "String")) (field "loAtItself" (TyCon "Bool"))))) ())
(DTypeSig false "refusedAtItself" (TyFun (TyTuple (TyCon "TcDiag") (TyApp (TyCon "Option") (TyCon "Loss"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "refusedAtItself" ((PTuple PWild (PCon "Some" (PVar "loss")))) (EIf (EFieldAccess (EVar "loss") "loAtItself") (EApp (EVar "Some") (EFieldAccess (EVar "loss") "loNote")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refusedAtItself" (PWild) (EVar "None"))
(DTypeSig false "followsFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "TcDiag") (TyApp (TyCon "Option") (TyCon "Loss"))) (TyCon "Bool"))))
(DFunDef false "followsFrom" ((PVar "refused") (PTuple PWild (PCon "Some" (PVar "loss")))) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "loss") "loAtItself")) (EApp (EApp (EVar "contains") (EFieldAccess (EVar "loss") "loNote")) (EVar "refused"))))
(DFunDef false "followsFrom" (PWild PWild) (EVar "False"))
(DTypeSig false "rootsPassed" (TyFun (TyCon "TcDiag") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "rootsPassed" ((PCon "TcDiag" PWild PWild PWild PWild PWild PWild (PCon "TcPastRoots" (PVar "roots")))) (EVar "roots"))
(DFunDef false "rootsPassed" (PWild) (EListLit))
(DTypeSig false "localFunctionHelp" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "DeclBody"))) (TyFun (TyCon "TcDiag") (TyTuple (TyCon "TcDiag") (TyApp (TyCon "Option") (TyCon "Loss"))))))
(DFunDef false "localFunctionHelp" ((PVar "bodies") (PAs "d" (PCon "TcDiag" (PVar "code") (PVar "sev") (PCon "Some" (PVar "loc")) (PVar "msg") (PVar "help") (PVar "fix") (PVar "behind")))) (EBlock (DoLet false false (PVar "roots") (EApp (EVar "rootsPassed") (EVar "d"))) (DoLet false false (PVar "explained") (EApp (EApp (EVar "findMap") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EMatch (EApp (EApp (EVar "pathTo") (EVar "loc")) (EVar "body")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "at") PWild) () (EApp (EApp (EApp (EVar "lossIn") (EVar "roots")) (EVar "body")) (EVar "at")))))) (EIf (EApp (EVar "isNonEmptyL") (EVar "roots")) (EApp (EApp (EVar "bodiesAt") (EVar "loc")) (EVar "bodies")) (EListLit)))) (DoExpr (EMatch (EVar "explained") (arm (PCon "None") () (ETuple (EVar "d") (EVar "None"))) (arm (PCon "Some" (PTuple (PVar "loss") (PVar "onlyLocal"))) () (EBlock (DoLet false false (PVar "alone") (EApp (EVar "pastRootHelp") (EFieldAccess (EVar "loss") "loNote"))) (DoLet false false (PVar "said") (EIf (EVar "onlyLocal") (EVar "alone") (EApp (EApp (EApp (EVar "option") (EVar "alone")) (ELam ((PVar "h")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "loss") "loNote"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString ""))))) (EVar "help")))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EApp (EVar "Some") (EVar "loc"))) (EVar "msg")) (EApp (EVar "Some") (EVar "said"))) (EVar "fix")) (EVar "behind")) (EApp (EVar "Some") (EVar "loss"))))))))))
(DFunDef false "localFunctionHelp" (PWild (PVar "d")) (ETuple (EVar "d") (EVar "None")))
(DData Private "LocalFunction" () ((variant "LocalFunction" (ConNamed (field "lfName" (TyCon "String")) (field "lfBinder" (TyCon "BinderId")) (field "lfClauses" (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (field "lfType" (TyApp (TyCon "Option") (TyCon "Ty")))))) ())
(DTypeSig false "lossIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Loss") (TyCon "Bool")))))))
(DFunDef false "lossIn" ((PVar "roots") (PVar "body") (PVar "at")) (EBlock (DoLet false false (PVar "locals") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EApp (EVar "holds") (EApp (EVar "usesBinder") (EFieldAccess (EVar "f") "lfBinder"))) (EVar "at")))) (EApp (EVar "localsIn") (EVar "body")))) (DoLet false false (PVar "onlyLocal") (EApp (EVar "not") (EApp (EApp (EVar "holds") (ELam ((PVar "e")) (EBinOp "==" (EApp (EApp (EVar "extendsRoot") (EVar "roots")) (EVar "e")) (EApp (EVar "Some") (EVar "False"))))) (EVar "body")))) (DoLet false true (PVar "loss") (ELam ((PVar "f")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "note")) (ETuple (ERecordCreate "Loss" ((fa "loNote" (EVar "note")) (fa "loAtItself" (EApp (EApp (EVar "holdsText") (EVar "f")) (EVar "at"))))) (EVar "onlyLocal")))) (EApp (EApp (EVar "lossOf") (EVar "roots")) (EVar "f"))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "loss")) (EVar "locals")))))
(DTypeSig false "holdsText" (TyFun (TyCon "LocalFunction") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "holdsText" ((PVar "f") (PVar "at")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "at")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "outer")) () (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "body"))) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "inner")) (EApp (EApp (EVar "locWithin") (EVar "outer")) (EVar "inner")))) (EApp (EVar "exprSpanLoc") (EVar "body"))))) (EFieldAccess (EVar "f") "lfClauses")))))
(DTypeSig false "lossOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LocalFunction") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lossOf" ((PVar "roots") (PVar "f")) (EMatch (EApp (EApp (EVar "findMap") (EApp (EVar "movedRoot") (EVar "f"))) (EApp (EVar "rootParams") (EVar "f"))) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EApp (EApp (EVar "selfCallNote") (EApp (EVar "writtenNames") (EFieldAccess (EVar "f") "lfName"))) (EApp (EVar "writtenNames") (EVar "r"))))) (arm (PCon "None") () (EBlock (DoLet false true (PVar "builds") (ELam ((PTuple (PVar "ps") (PVar "body"))) (EBlock (DoLet false false (PVar "known") (EBinOp "++" (EVar "roots") (EApp (EApp (EDictApp "flatMap") (EVar "patBoundNames")) (EVar "ps")))) (DoExpr (EApp (EApp (EVar "holds") (ELam ((PVar "e")) (EBinOp "==" (EApp (EApp (EVar "extendsRoot") (EVar "known")) (EVar "e")) (EApp (EVar "Some") (EVar "True"))))) (EVar "body")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EApp (EVar "rootParams") (EVar "f"))) (EApp (EApp (EDictApp "any") (EVar "builds")) (EFieldAccess (EVar "f") "lfClauses"))) (EApp (EVar "Some") (EApp (EApp (EVar "unreadResultNote") (EApp (EVar "writtenNames") (EFieldAccess (EVar "f") "lfName"))) (EApp (EApp (EVar "joinWith") (ELit (LString "`, `"))) (EVar "roots")))) (EVar "None")))))))
(DTypeSig false "rootParams" (TyFun (TyCon "LocalFunction") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "rootParams" ((PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PCon "TyFun" (PCon "TyNamed" PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))) (clause ((PVar "i") (PCon "TyFun" PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (clause ((PVar "i") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "go") (EVar "i")) (EVar "t"))) (clause (PWild (POr (PCon "TyCon" PWild PWild PWild) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit)))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "go") (ELit (LInt 0)))) (EFieldAccess (EVar "f") "lfType"))))
(DTypeSig false "movedRoot" (TyFun (TyCon "LocalFunction") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "movedRoot" ((PVar "f") (PVar "i")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EVar "ps"))) (ELam ((PVar "param")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EVar "patBoundNames") (EVar "param")))) (ELam ((PVar "name")) (ELet false (PVar "moves") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "spine") (EVar "e")) (EListLit)) (arm (PTuple (PVar "hd") (PAs "args" (PCons PWild PWild))) ((GBool (EApp (EApp (EVar "usesBinder") (EFieldAccess (EVar "f") "lfBinder")) (EApp (EVar "stripLocE") (EVar "hd"))))) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "arg")) (EBinOp "/=" (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "arg"))) (EApp (EVar "Some") (EVar "name"))))) (EApp (EApp (EVar "get") (EVar "i")) (EVar "args")))) (arm PWild () (EVar "False")))) (EIf (EApp (EApp (EVar "holds") (EVar "moves")) (EVar "body")) (EApp (EVar "Some") (EVar "name")) (EVar "None"))))))))) (EFieldAccess (EVar "f") "lfClauses")))
(DTypeSig false "usesBinder" (TyFun (TyCon "BinderId") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "usesBinder" ((PVar "b") (POr (PCon "ERef" PWild (PCon "Local" (PVar "used"))) (PCon "EDictAt" PWild (PCon "Local" (PVar "used")) PWild))) (EBinOp "==" (EVar "used") (EVar "b")))
(DFunDef false "usesBinder" (PWild PWild) (EVar "False"))
(DTypeSig false "holds" (TyFun (TyFun (TyCon "Expr") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "holds" ((PVar "want") (PVar "e")) (EBinOp "||" (EApp (EVar "want") (EVar "e")) (EApp (EApp (EDictApp "any") (EApp (EVar "holds") (EVar "want"))) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "extendsRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Bool")))))
(DFunDef false "extendsRoot" ((PVar "names") (PVar "e")) (EMatch (EApp (EVar "operands") (EVar "e")) (arm (PCons (PVar "first") (PAs "rest" (PCons (PVar "next") PWild))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "occurrenceName") (EVar "first"))) (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "names")) (EApp (EVar "Some") (EBinOp "&&" (EApp (EVar "beginsWithSlash") (EVar "next")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "hasDots")) (EVar "rest"))))) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "beginsWithSlash" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "beginsWithSlash" ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "s")))
(DFunDef false "beginsWithSlash" (PWild) (EVar "False"))
(DTypeSig false "hasDots" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "hasDots" ((PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EApp (EVar "S.contains") (ELit (LString ".."))) (EVar "s")))
(DFunDef false "hasDots" (PWild) (EVar "False"))
(DTypeSig false "operands" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "operands" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "++")) (PVar "a") (PVar "b") PWild) () (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isEmptyText"))) (EBinOp "++" (EApp (EVar "appended") (EVar "a")) (EApp (EVar "appended") (EVar "b"))))) (arm PWild () (EListLit))))
(DTypeSig false "isEmptyText" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isEmptyText" ((PCon "ELit" (PCon "LString" (PLit (LString ""))))) (EVar "True"))
(DFunDef false "isEmptyText" (PWild) (EVar "False"))
(DTypeSig false "appended" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "appended" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "++")) (PVar "a") (PVar "b") PWild) () (EBinOp "++" (EApp (EVar "appended") (EVar "a")) (EApp (EVar "appended") (EVar "b")))) (arm (PCon "EAnnot" (PVar "inner") PWild) () (EApp (EVar "appended") (EVar "inner"))) (arm (PCon "EApp" (PVar "f") (PVar "x")) ((GBool (EApp (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "S.endsWith") (ELit (LString "display")))) (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EVar "f")))))) (EApp (EVar "appended") (EVar "x"))) (arm (PVar "other") () (EListLit (EVar "other")))))
(DTypeSig false "localsIn" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "LocalFunction"))))
(DFunDef false "localsIn" ((PVar "e")) (EBinOp "++" (EApp (EVar "boundHere") (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EVar "localsIn")) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "boundHere" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "LocalFunction"))))
(DFunDef false "boundHere" ((PCon "ELet" PWild PWild (PCon "PVar" (PVar "name") PWild (PVar "binder")) (PVar "rhs") PWild)) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "f")) (EListLit (EVar "f")))) (EApp (EApp (EApp (EVar "localFunction") (EVar "name")) (EVar "binder")) (EListLit (ETuple (EListLit) (EVar "rhs"))))))
(DFunDef false "boundHere" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "stmt")) (EMatch (EVar "stmt") (arm (PCon "DoLet" PWild PWild (PCon "PVar" (PVar "name") PWild (PVar "binder")) (PVar "rhs") PWild) () (EApp (EApp (EApp (EVar "localFunction") (EVar "name")) (EVar "binder")) (EListLit (ETuple (EListLit) (EVar "rhs"))))) (arm PWild () (EVar "None"))))) (EVar "stmts")))
(DFunDef false "boundHere" ((PCon "ELetGroup" (PVar "binds") PWild)) (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "LetBind" (PVar "name") (PVar "clauses") PWild (PVar "binder"))) (EApp (EApp (EApp (EVar "localFunction") (EVar "name")) (EVar "binder")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "FunClause" (PVar "ps") (PVar "rhs"))) (ETuple (EVar "ps") (EVar "rhs")))) (EVar "clauses"))))) (EVar "binds")))
(DFunDef false "boundHere" (PWild) (EListLit))
(DTypeSig false "localFunction" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyApp (TyCon "Option") (TyCon "LocalFunction"))))))
(DFunDef false "localFunction" ((PVar "name") (PVar "binder") (PList (PTuple (PList) (PVar "rhs")))) (EBlock (DoLet false false (PTuple (PVar "written") (PVar "value")) (EMatch (EApp (EVar "stripLocE") (EVar "rhs")) (arm (PCon "EAnnot" (PVar "inner") (PVar "ty")) () (ETuple (EApp (EVar "Some") (EVar "ty")) (EApp (EVar "stripLocE") (EVar "inner")))) (arm (PVar "other") () (ETuple (EVar "None") (EVar "other"))))) (DoExpr (EMatch (EVar "value") (arm (PCon "ELam" (PVar "ps") (PVar "body")) () (EApp (EVar "Some") (ERecordCreate "LocalFunction" ((fa "lfName" (EVar "name")) (fa "lfBinder" (EVar "binder")) (fa "lfClauses" (EListLit (ETuple (EVar "ps") (EVar "body")))) (fa "lfType" (EVar "written")))))) (arm PWild () (EVar "None"))))))
(DFunDef false "localFunction" ((PVar "name") (PVar "binder") (PVar "clauses")) (EApp (EVar "Some") (ERecordCreate "LocalFunction" ((fa "lfName" (EVar "name")) (fa "lfBinder" (EVar "binder")) (fa "lfClauses" (EVar "clauses")) (fa "lfType" (EVar "None"))))))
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
