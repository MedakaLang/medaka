# META
source_lines=793
stages=DESUGAR,MARK
# SOURCE
-- tc_error_causes: what the type errors of a module come from.
--
-- One mistake is one report.  A binding of the wrong type clashes at each of its uses, and
-- a wrong signature at each part of the body it types and at each call.  Such errors name
-- the same types and share the binding they come from; the report kept is the one nearest
-- to it, and it holds the others, whose lines its text names.  A report stands for every
-- group, so no program is accepted for it, and with the mistake put right an error of
-- another cause is reported at its own place.
--
-- What a report clashes on is read from the types it carries (`Clash`), never from its
-- text.

import types.tc_diag_text.{
  exportedIntHelp, performingLocalHelp, swappedArgumentsHelp
}
import types.tc_types.{ModuleCtx}
import types.tc_diag.{stdlibOwnsModule}
import types.tc_expr_shape.{appSpineExpr, occurrenceName}
import types.tc_mono.{
  headTyconNameMono, monoUnboundIds, oblArgKeyNaming, tconBuiltin, typesClash,
  tyvarId
}
import types.tc_bindings.{ModuleSeed}
import frontend.ast.{
  Arm(..), BinderId(..), Decl(..), DoStmt(..), Expr(..), FunClause(..),
  Guard(..), GuardArm(..), LetBind(..), Loc(..), NameRef(..), Pat, patBinders,
  stripLocE
}
import frontend.ast_walk.{
  BodyOwner(..), childExprs, declBodies, DeclBody(..), firstExprLoc
}
import frontend.resolve_error_text.{againOnLines}
import frontend.resolve_suggest.{startsUpper}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omLookup
}
import support.util.{anyList, lenKey, reverseL}
import types.publish.{
  ArgumentPlace(..), Behind(..), Clash(..), TcDiag(..), tcLoc
}
import types.repr.{Mono(..), Scheme(..), normalize}
import list.{findMap, indexed, last, sort, sortOn, unique, uniqueOn, zipWith}
import map as Map
import set as Set
import string.{split, stripPrefix}

-- An error that a binding of the wrong type can repeat: its place in the list, the start
-- of its span, and what clashes.
data Located = Located {
  clIndex : Int,
  clStart : (Int, Int),
  clTypes : Clash,
  clReport : TcDiag,
}

helpOf : Located -> Option String
helpOf c =
  let (TcDiag _ _ _ _ help _ _) = c.clReport
  help

-- The errors [diags] of the module [decls] as they are reported.  [importedIntOf] is the
-- module an imported name comes from, for a name that is an `Int` there; [performing] are
-- the locals that keep one type because their right-hand sides perform, with their names.
export
reportsByCause : (String -> Option String) ->
  List (BinderId, String) ->
  List Decl ->
  List TcDiag ->
  List TcDiag
reportsByCause importedIntOf performing decls diags = match clashesOf 0 diags
  [] => diags
  clashes =>
    let causes = causesAt decls (map (c => c.clStart) clashes)
    let rows = placed causes clashes
    let swaps = swapsIn rows
    let reports =
      fold noteGroup Map.empty (flatMap byDiagnosis (grouped decls rows swaps))
    let imported = fold (noteImportedInt importedIntOf causes) Map.empty clashes
    let oneType = usedAgain performing decls
    let named = fold (noteOneType oneType causes) imported clashes
    let helps = fold noteSwap named swaps
    withReports reports 0 (withHelps helps 0 diags)

-- The names of the locals [performing] by their keys, of those with two uses or more: a
-- local with one use is given no second type.
usedAgain : List (BinderId, String) -> List Decl -> OrdMap String
usedAgain [] _ = omEmpty
usedAgain performing decls =
  let names =
    fold (acc (b, n) => omInsert (localBinding b) n acc) omEmpty performing
  let addUse acc key = Map.insertWith (+) key 1 acc
  let usesIn acc e =
    let here = match occurrence e
      Some key if omHasKey key names => addUse acc key
      _ => acc
    fold usesIn here (childExprs e)
  let uses =
    fold
      usesIn
      Map.empty
      (flatMap (d => map ((DeclBody _ body) => body) (declBodies d)) decls)
  fold
    (acc (b, n) =>
      if optionOr 0 (Map.get (localBinding b) uses) > 1 then
        omInsert (localBinding b) n acc
      else
        acc)
    omEmpty
    performing

-- A clash at a use of a local that keeps one type says why it does.
noteOneType : OrdMap String ->
  OrdMap (List Cause) ->
  Map.Map Int String ->
  Located ->
  Map.Map Int String
noteOneType oneType causes helps c =
  let named cause = match cause
    Bound b => omLookup b oneType
    _ => None
  match findMap named (optionOr [] (omLookup (startKey c.clStart) causes))
    Some n => Map.insert c.clIndex (performingLocalHelp n) helps
    None => helps

-- The module that exports the imported name [n], where that is a module of the program and
-- the name is an `Int` there.
export
importedInt : ModuleCtx -> ModuleSeed -> String -> Option String
importedInt mctx seed n = match (
  omLookup n seed.msImportedValues,
  omLookup n mctx.mcCells.currentImportDefinersRef.value,
)
  (Some (Forall _ _ _ _ _ t), Some mid) if isBuiltin "Int" t
    && not (stdlibOwnsModule mctx.mcGraph mid) => Some mid
  _ => None

isBuiltin : String -> Mono -> Bool
isBuiltin n t = shapeKey t == shapeKey (tconBuiltin n)

-- A whole number exported with no signature is an `Int`, whatever its importers want of it.
noteImportedInt : (String -> Option String) ->
  OrdMap (List Cause) ->
  Map.Map Int String ->
  Located ->
  Map.Map Int String
noteImportedInt importedIntOf causes helps c =
  let bound =
    filterMap
      (cause => match cause
        Bound b => stripPrefix globalMark b
        _ => None)
      (optionOr [] (omLookup (startKey c.clStart) causes))
  let imported = findMap (n => map (mid => (n, mid)) (importedIntOf n)) bound
  match (c.clTypes, imported)
    (Mismatched a b _, Some (n, mid)) if isBuiltin "Int" a
        && isBuiltin "Float" b
      || isBuiltin "Float" a && isBuiltin "Int" b =>
      Map.insert c.clIndex (exportedIntHelp n mid) helps
    _ => helps

withHelps : Map.Map Int String -> Int -> List TcDiag -> List TcDiag
withHelps _ _ [] = []
withHelps helps i (d :: rest) =
  let (TcDiag code sev loc msg _ _ behind) = d
  let here = match Map.get i helps
    None => d
    Some help => TcDiag code sev loc msg (Some help) None behind
  here :: withHelps helps (i + 1) rest

clashesOf : Int -> List TcDiag -> List Located
clashesOf _ [] = []
clashesOf i (d :: rest) = match d
  TcDiag _ _ (Some (Loc _ line col _ _)) _ _ _ (TcClash types) =>
    Located {
        clIndex = i,
        clStart = (line, col),
        clTypes = types,
        clReport = d,
      }
      :: clashesOf (i + 1) rest
  _ => clashesOf (i + 1) rest

-- Errors with different helps are of different mistakes: two calls that take one argument
-- can each be of a function that the wrong module supplies.
byDiagnosis : List (Located, Nearness) -> List (List (Located, Nearness))
byDiagnosis members =
  let note acc m = Map.insertWith (++) (helpOf (fst m)) [m] acc
  let groups = fold note Map.empty members
  let diagnoses = filter isSome (Map.keys groups)
  if length diagnoses > 1 then Map.values groups else [members]

-- What becomes of an error of a group: another one stands for it, or it stands for
-- these, with this help where it has none of its own.
data Standing = LeftOut | StandsFor (List TcDiag) (Option String)

-- [diags] with each error as [reports] has it.
withReports : Map.Map Int Standing -> Int -> List TcDiag -> List TcDiag
withReports _ _ [] = []
withReports reports i (d :: rest) =
  let later = withReports reports (i + 1) rest
  match Map.get i reports
    None => d :: later
    Some LeftOut => later
    Some (StandsFor others otherHelp) =>
      let (TcDiag code sev loc msg help fix _) = d
      let lineOf r = map ((Loc _ line _ _ _) => line) (tcLoc r)
      let lines =
        others
          |> filterMap lineOf
          |> filter (l => Some l /= lineOf d)
          |> unique
          |> sort
      let behind =
        if isEmpty others then TcAlone else TcAlsoAt (againOnLines lines) others
      TcDiag code sev loc msg (orElse help otherHelp) fix behind :: later

-- Where an error stands to the mistake behind it, the nearest place first: in the body of
-- the binding at fault, at a use of it, at a call as a whole.
data Nearness = InBinding | AtUse | AtCall deriving (Eq, Ord)

-- A group's report is its error nearest the mistake, the first in the source of those: of
-- a branch and the `if` it belongs to, the `if`, whose wanted type a signature gives.
noteGroup : Map.Map Int Standing ->
  List (Located, Nearness) ->
  Map.Map Int Standing
noteGroup reports members =
  match sortOn ((c, nearness) => (nearness, c.clStart)) members
    (nearest, _) :: rest@(_ :: _) =>
      let others = map fst rest
      let helpThere c = if c.clStart == nearest.clStart then helpOf c else None
      let elsewhere =
        others
          |> filter (c => c.clStart /= nearest.clStart)
          |> uniqueOn (c => c.clStart)
          |> sortOn (c => c.clStart)
          |> map (c => c.clReport)
      fold
        (acc c => Map.insert c.clIndex LeftOut acc)
        (Map.insert
          nearest.clIndex
          (StandsFor elsewhere (findMap helpThere others))
          reports)
        others
    _ => reports

-- ── the causes of an error ───────────────────────────────────────────────────

-- What can be at fault where an expression clashes:
--   Bound b    the value of the binding [b], which the expression is
--   Within b   the type of [b], which types the expression: a parameter of [b] or its result
--   Applied b  the type of [b], at a call: the call or one of its arguments
--   Argument c the arguments of the call [c], of which the expression is one
--   Result c   the same, the expression being the call
--   Callee n   nothing by itself: the name, as written, of the function that the expression
--              is an argument of
data Cause =
  | Bound String
  | Within String
  | Applied String
  | Argument String
  | Result String
  | Callee String
  deriving (Eq)

-- The causes by the start of the expression, for the starts [wanted].
causesAt : List Decl -> List (Int, Int) -> OrdMap (List Cause)
causesAt decls wanted =
  let sites = Sites {
    siWanted = fold (acc at => omInsert (startKey at) () acc) omEmpty wanted,
    siCauses = Ref omEmpty,
    siBinders = Ref omEmpty,
  }
  each (d => each (walkBody sites) (declBodies d)) decls
  sites.siCauses.value

data Sites = Sites {
  siWanted : OrdMap Unit,
  siCauses : Ref (OrdMap (List Cause)),
  siBinders : Ref (OrdMap (List Cause)),  -- what a local binder's own type comes from
}

startKey : (Int, Int) -> String
startKey (line, col) = "\{intToString line}:\{intToString col}"

walkBody : Sites -> DeclBody -> Unit
walkBody sites (DeclBody owner body) = match owner
  OwnerClause name ps => walkClause sites (globalBinding name) ps body
  OwnerLetGroup name ps => walkClause sites (globalBinding name) ps body
  _ => walk sites [] body

walkClause : Sites -> String -> List Pat -> Expr -> Unit
walkClause sites binding ps body =
  each (bindFrom sites [Within binding]) ps
  walk sites [Within binding] body

-- Notes that the binders of a pattern take their types from [causes].
bindFrom : Sites -> List Cause -> Pat -> Unit
bindFrom sites causes p =
  each
    ((_, b) =>
      sites.siBinders := omInsert (localBinding b) causes !sites.siBinders)
    (patBinders p)

-- A binding by a key: a name of the module's scope, or a local binder.
globalBinding : String -> String
globalBinding n = "\{globalMark}\{n}"

globalMark : String
globalMark = "g:"

-- Whether the key [binding] is of a constructor, by the case of its last name.
namesConstructor : String -> Bool
namesConstructor binding =
  option
    False
    startsUpper
    (andThen (stripPrefix globalMark binding) (last << split "."))

-- The key of a local binder in a table of them.
export
localBinding : BinderId -> String
localBinding (BinderId m i) = "\{m}#\{intToString i}"

-- Notes the causes of [e] and of what it holds.  [result] is the cause that [e]'s own
-- place gives it: the binding whose result it is, or the call it is an argument of.
walk : Sites -> List Cause -> Expr -> Unit
walk sites result e =
  note sites e (result ++ valueCauses sites e)
  walkInside sites result (stripLocE e)

walkInside : Sites -> List Cause -> Expr -> Unit
walkInside sites result (EDoOrigin _ inner) = walk sites result inner
walkInside sites _ (e@(EApp _ _)) = walkCall sites (argumentCauses e) e
walkInside sites _ (ELam ps body) =
  each (bindFrom sites []) ps
  walk sites [] body
walkInside sites result (ELet _ _ p rhs body) =
  walkBinding sites p rhs
  walk sites result body
walkInside sites result (ELetGroup binds body) =
  each
    ((LetBind _ clauses _ b) =>
      each
        ((FunClause ps rhs) => walkClause sites (localBinding b) ps rhs)
        clauses)
    binds
  walk sites result body
walkInside sites result (EMatch scrutinee arms) =
  walk sites [] scrutinee
  each
    ((Arm p guards body) =>
      bindFrom sites (valueCauses sites scrutinee) p
      each (walkGuard sites) guards
      walk sites result body)
    arms
walkInside sites result (EIf c t f) =
  walk sites [] c
  walk sites result t
  walk sites result f
walkInside sites result (EGuards arms) =
  each
    ((GuardArm guards body) =>
      each (walkGuard sites) guards
      walk sites result body)
    arms
walkInside sites result (EBlock stmts) = walkStmts sites result stmts
walkInside sites _ (EDo _ stmts) = walkStmts sites [] stmts
walkInside sites _ e = each (walk sites []) (childExprs e)

-- A call: its arguments, each with [callee]'s causes, and a head that is no name.
walkCall : Sites -> List Cause -> Expr -> Unit
walkCall sites callee call = go call
  where
    go (EApp f x) =
      go f
      walk sites callee x
    go (ELoc _ inner) = go inner
    go e = match occurrence e
      Some _ => ()
      None => walk sites [] e

walkGuard : Sites -> Guard -> Unit
walkGuard sites (GBool c) = walk sites [] c
walkGuard sites (GBind p e) = walkBinding sites p e

walkBinding : Sites -> Pat -> Expr -> Unit
walkBinding sites p rhs =
  walk sites [] rhs
  bindFrom sites (valueCauses sites rhs) p

walkStmts : Sites -> List Cause -> List DoStmt -> Unit
walkStmts sites result stmts = go stmts
  where
    go [] = ()
    go [DoExpr e] = walk sites result e
    go (stmt :: rest) =
      walkStmt sites stmt
      go rest

walkStmt : Sites -> DoStmt -> Unit
walkStmt sites (DoExpr e) = walk sites [] e
walkStmt sites (DoBind p e) = walkBinding sites p e
walkStmt sites (DoLet _ _ p e _) = walkBinding sites p e
walkStmt sites (DoAssign _ e) = walk sites [] e

note : Sites -> Expr -> List Cause -> Unit
note sites e causes = match firstExprLoc e
  Some (Loc _ line col _ _) if not (isEmpty causes)
    && omHasKey (startKey (line, col)) sites.siWanted =>
    let key = startKey (line, col)
    sites.siCauses :=
      omInsert
        key
        (causes ++ optionOr [] (omLookup key !sites.siCauses))
        !sites.siCauses
  _ => ()

-- Where the type of [e] comes from: the binding it names and what that one's comes from,
-- or the function it calls.
valueCauses : Sites -> Expr -> List Cause
valueCauses sites (ELoc _ inner) = valueCauses sites inner
valueCauses _ (e@(EApp _ _)) = headCauses e ++ map Result (callsOf e)
valueCauses sites (EBinOp _ a b _) = valueCauses sites a ++ valueCauses sites b
valueCauses sites (EListLit es) = flatMap (valueCauses sites) es
valueCauses sites (EArrayLit es) = flatMap (valueCauses sites) es
valueCauses sites (ETuple es) = flatMap (valueCauses sites) es
-- A constructor is of the type its declaration names, which no use of it can make
-- wrong: where two of them clash, each stands in the wrong place itself.
valueCauses sites e = match occurrence e
  Some binding if namesConstructor binding => []
  Some binding =>
    Bound binding :: optionOr [] (omLookup binding !sites.siBinders)
  None => []

argumentCauses : Expr -> List Cause
argumentCauses e =
  headCauses e
    ++ map Callee (toList (occurrenceName (stripLocE (fst (appSpineExpr e)))))
    ++ map Argument (callsOf e)

-- A call, by where it starts.
callsOf : Expr -> List String
callsOf e = toList (map callKey (firstExprLoc e))

callKey : Loc -> String
callKey (Loc _ line col _ _) = startKey (line, col)

headCauses : Expr -> List Cause
headCauses (EApp f _) = headCauses f
headCauses (ELoc _ inner) = headCauses inner
headCauses e = match occurrence e
  Some binding => [Applied binding]
  None => []

occurrence : Expr -> Option String
occurrence (ERef n ref) = Some (bindingOf n ref)
occurrence (EDictAt n ref _) = Some (bindingOf n ref)
occurrence (EVar n) = Some (globalBinding n)
occurrence _ = None

bindingOf : String -> NameRef -> String
bindingOf _ (Local b) = localBinding b
bindingOf n (Global _) = globalBinding n

-- ── the groups ───────────────────────────────────────────────────────────────

-- An error with the causes its place can have and the key of the types it names.
data Placed = Placed Located (List Cause) String

placed : OrdMap (List Cause) -> List Located -> List Placed
placed causes clashes =
  let pairs =
    omFromNames (filterMap (pairKey << (c => c.clTypes)) clashes) omEmpty
  map
    (c =>
      Placed
        c
        (optionOr [] (omLookup (startKey c.clStart) causes))
        (typesKey pairs c.clTypes))
    clashes

-- The clashes [rows] by the mistake behind them, [swaps] the calls among them whose two
-- arguments are in each other's place.
grouped : List Decl ->
  List Placed ->
  List Swap ->
  List (List (Located, Nearness))
grouped decls rows swaps =
  let own = declaredTypes decls
  let faulty = omFromNames (flatMap withinKeys rows) omEmpty
  let misplaced = fold swapKeys (misplacedKeys rows) swaps
  let keyed = map (rowKeys own faulty misplaced) rows
  let called = omFromNames (flatMap appliedKeys rows) omEmpty
  joinedByKey (zipWith (row keys => (nearness called row, keys)) rows keyed)

rowKeys : OrdMap Unit ->
  OrdMap Unit ->
  Map.Map Int (List String) ->
  Placed ->
  List String
rowKeys own faulty misplaced row =
  let (Placed c causes types) = row
  let missing = match c.clTypes
    MissingImpl _ (t :: _) if option
      False
      (n => omHasKey n own)
      (headTyconNameMono t) => [types]
    AmbiguousGoal _ _ => [types]
    _ => []
  let bound =
    filterMap
      (cause => match cause
        Bound b => Some "\{b} is \{types}"
        _ => None)
      causes
  let applied = filter (k => omHasKey k faulty) (appliedKeys row)
  let moved = optionOr [] (Map.get c.clIndex misplaced)
  missing ++ bound ++ withinKeys row ++ applied ++ moved

-- An error stands in the binding at fault where a call of the binding clashes too, by the
-- keys [called] of such calls.
nearness : OrdMap Unit -> Placed -> (Located, Nearness)
nearness called row =
  let (Placed c causes _) = row
  let isCall =
    anyList
      (cause => match cause
        Result _ => True
        _ => False)
      causes
  if anyList (k => omHasKey k called) (withinKeys row) then
    (c, InBinding)
  else if isCall then
    (c, AtCall)
  else
    (c, AtUse)

-- What a place among a call's arguments wants and what it is given, whole types both.  A
-- call still short of an argument wants the type its result says it waits for, and is
-- given none.
data Side = Side {
  sdError : Int,
  sdStart : (Int, Int),
  sdCallee : Option String,
  sdCall : String,
  sdWanted : Mono,
  sdGiven : Option Mono,
}

argumentSides : Placed -> List Side
argumentSides (Placed c causes _) = match c.clTypes
  Mismatched a b place =>
    let (wanted, given) = option (a, b) (p => (p.apWanted, p.apGiven)) place
    let sideOf call t known = Side {
      sdError = c.clIndex,
      sdStart = c.clStart,
      sdCallee = findMap calleeOf causes,
      sdCall = call,
      sdWanted = t,
      sdGiven = known,
    }
    let ownCall = andThen place (p => map callKey p.apCall)
    let argumentOf call = match ownCall
      Some own if own /= call => None
      _ => Some (sideOf call wanted (Some given))
    filterMap
      (cause => match (cause, normalize given)
        (Argument call, _) => argumentOf call
        (Result call, TFun t _ _) => Some (sideOf call t None)
        _ => None)
      causes
  _ => []

-- A call given a function where it takes a value and a value where it takes a function.
-- The types of the two places are open, as `a -> b c` and `b c` are, so they are no one
-- argument's type and `outOfPlace` does not tell them.
data Swap = Swap { swFirst : Side, swSecond : Side }

calleeOf : Cause -> Option String
calleeOf (Callee n) = Some n
calleeOf _ = None

swapsIn : List Placed -> List Swap
swapsIn rows = flatMap swapOf (byCall rows)

swapOf : List Side -> List Swap
swapOf sides = match sortOn (s => s.sdStart) sides
  [a, b] => match (a.sdGiven, b.sdGiven)
    (Some x, Some y) =>
      let reversed =
        isFunction a.sdWanted /= isFunction b.sdWanted
          && isFunction x == isFunction b.sdWanted
          && isFunction y == isFunction a.sdWanted
      let (wanted, value) =
        if isFunction x then (a.sdWanted, y) else (b.sdWanted, x)
      if reversed
        && isSome (headTyconNameMono value)
        && not (typesClash wanted value) then
        [Swap { swFirst = a, swSecond = b }]
      else
        []
    _ => []
  _ => []

isFunction : Mono -> Bool
isFunction t = match normalize t
  TFun _ _ _ => True
  _ => False

swapKeys : Map.Map Int (List String) -> Swap -> Map.Map Int (List String)
swapKeys keys (Swap { swFirst, swSecond }) =
  fold
    (acc s => Map.insertWith (++) s.sdError ["\{s.sdCall} swapped"] acc)
    keys
    [swFirst, swSecond]

-- Both errors of the call say which argument comes first.
noteSwap : Map.Map Int String -> Swap -> Map.Map Int String
noteSwap helps (Swap { swFirst, swSecond }) =
  let help = swappedArgumentsHelp swFirst.sdCallee (isFunction swFirst.sdWanted)
  Map.insert swFirst.sdError help (Map.insert swSecond.sdError help helps)

byCall : List Placed -> List (List Side)
byCall rows =
  Map.values
    (fold
      (acc s => Map.insertWith (++) s.sdCall [s] acc)
      Map.empty
      (flatMap argumentSides rows))

-- The keys, by error, that join the arguments of a call that are each in another's place.
misplacedKeys : List Placed -> Map.Map Int (List String)
misplacedKeys rows =
  let keysOf (SideKeys { side, wanted, given }) = (
    side.sdError,
    map (t => "\{side.sdCall} places \{t}") (wanted :: toList given),
  )
  fold
    (acc (i, keys) => Map.insertWith (++) i keys acc)
    Map.empty
    (flatMap (map keysOf << outOfPlace << sideKeys) (byCall rows))

-- A side of a call with the keys of the type it wants and the one it was given.
data SideKeys = SideKeys { side : Side, wanted : String, given : Option String }

-- The sides of one call, each with the keys of its types.  Types that no argument needs
-- its rows or authorities to tell from its place are compared without them.
sideKeys : List Side -> List SideKeys
sideKeys sides =
  let alike s = Some (shapeKey s.sdWanted) == map shapeKey s.sdGiven
  let keyOf = if any alike sides then wholeKey else shapeKey
  map (s => SideKeys s (keyOf s.sdWanted) (map keyOf s.sdGiven)) sides

-- Of the wrong arguments [sides] of one call, those in another's place: each is what
-- another wants.  In a call that has all its arguments another is also what each wants;
-- in one that is short of an argument the rest have moved along, and one type is missing.
-- Two arguments of which only one is what the other wants are two mistakes.
outOfPlace : List SideKeys -> List SideKeys
outOfPlace sides =
  let wanted = Set.fromList (map (s => s.wanted) sides)
  let given = Set.fromList (filterMap (s => s.given) sides)
  let isShort = any (s => isNone s.given) sides
  let fits s = match (s : SideKeys).given
    None => Set.has s.wanted given
    Some t => Set.has t wanted && (isShort || Set.has s.wanted given)
  let kept = filter fits sides
  if length kept == length sides then sides else outOfPlace kept

-- The keys under which a call of a function finds a clash in the function's own body.  Two
-- calls of a function whose body agrees with its type are two mistakes.
withinKeys : Placed -> List String
withinKeys (Placed _ causes types) =
  filterMap
    (cause => match cause
      Within b => Some (withinKey types b)
      _ => None)
    causes

appliedKeys : Placed -> List String
appliedKeys (Placed _ causes types) =
  filterMap
    (cause => match cause
      Applied b => Some (withinKey types b)
      _ => None)
    causes

withinKey : String -> String -> String
withinKey types b = "\{b} has \{types}"

-- The types an error names, as a key.  `no impl of Num for T` is what a mismatch of `T`
-- with a number says at a literal or an operator, so it takes the key of the one mismatch
-- of `T` with a number, where there is one.
typesKey : OrdMap Unit -> Clash -> String
typesKey _ (Mismatched a b _) = mismatchKey a b
typesKey _ (AmbiguousGoal iface args) = "several \{goalKey iface args}"
typesKey pairs (MissingImpl iface args) = match args
  [t] if iface
    == "Num" =>
    match (filter
      (k => omHasKey k pairs)
      (map (n => mismatchKey t (tconBuiltin n)) ["Int", "Float"]))
      [only] => only
      _ => goalKey iface args
  _ => goalKey iface args

goalKey : String -> List Mono -> String
goalKey iface args = "\{iface} for \{stringConcat (map shapeKey args)}"

pairKey : Clash -> Option String
pairKey (Mismatched a b _) = Some (mismatchKey a b)
pairKey (MissingImpl _ _) = None
pairKey (AmbiguousGoal _ _) = None

-- Two types in either order.  Rows and authorities count where nothing else differs.
mismatchKey : Mono -> Mono -> String
mismatchKey a b =
  let (ka, kb) = (shapeKey a, shapeKey b)
  if ka < kb then
    "\{ka} vs \{kb}"
  else if kb < ka then
    "\{kb} vs \{ka}"
  else
    "\{wholeKey a} vs \{wholeKey b}"

-- A type as a key, its open variables numbered in the order it names them.  The shape
-- leaves out the rows and authorities, which often differ between two uses of one
-- binding.
wholeKey : Mono -> String
wholeKey t = oblArgKeyNaming (numberIn t) intToString t

shapeKey : Mono -> String
shapeKey t = go t
  where
    number = numberIn t
    go m = match normalize m
      TVar cell => "v\{number (tyvarId cell)}."
      TCon n _ => "c\{lenKey n}"
      TRigid n => "c\{lenKey n}"
      TApp a b => "a\{go a}\{go b}"
      TFun a _ b => "f\{go a}\{go b}"
      TQual a _ => go a
      TEff _ => "e"
      TAuth _ => "i"

numberIn : Mono -> Int -> String
numberIn t =
  let numbers =
    fold
      (acc id => Map.insertWith (_ old => old) id (Map.size acc) acc)
      Map.empty
      (monoUnboundIds t)
  id => option "" intToString (Map.get id numbers)

-- The types the module declares: an impl one of them lacks is one mistake wherever it is
-- needed.
declaredTypes : List Decl -> OrdMap Unit
declaredTypes decls = omFromNames (filterMap declaredType decls) omEmpty

declaredType : Decl -> Option String
declaredType (DData { dataName, ... }) = Some dataName
declaredType (DNewtype { newtypeName, ... }) = Some newtypeName
declaredType (DAttrib _ d) = declaredType d
declaredType _ = None

-- [rows] in groups: rows that share a key are together, through other rows too.  A row
-- that shares none is alone.
joinedByKey : List (a, List String) -> List (List a)
joinedByKey rows =
  let (_, groups) = fold addRow (omEmpty, Map.empty) (indexed rows)
  map (reverseL << fst) (Map.values groups)

-- The group of each key, and each group's rows and keys, under the number of a row in it.
addRow : (OrdMap Int, Map.Map Int (List a, List String)) ->
  (Int, (a, List String)) ->
  (OrdMap Int, Map.Map Int (List a, List String))
addRow (groupOf, groups) (i, (row, keys)) =
  match unique (filterMap (k => omLookup k groupOf) keys)
    [] => (pointed i keys groupOf, Map.insert i ([row], keys) groups)
    into :: others =>
      let joined = optionOr ([], []) (Map.get into groups)
      let absorbed = filterMap (g => Map.get g groups) others
      let moved = keys ++ flatMap snd absorbed
      (
        pointed into moved groupOf,
        fold (acc g => Map.delete g acc) groups others
          |> Map.insert into (
            row :: flatMap fst absorbed ++ fst joined,
            moved ++ snd joined,
          ),
      )

pointed : Int -> List String -> OrdMap Int -> OrdMap Int
pointed group keys groupOf = fold (acc k => omInsert k group acc) groupOf keys
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "exportedIntHelp" false) (mem "performingLocalHelp" false) (mem "swappedArgumentsHelp" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "stdlibOwnsModule" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "appSpineExpr" false) (mem "occurrenceName" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconNameMono" false) (mem "monoUnboundIds" false) (mem "oblArgKeyNaming" false) (mem "tconBuiltin" false) (mem "typesClash" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ModuleSeed" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "BinderId" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "LetBind" true) (mem "Loc" true) (mem "NameRef" true) (mem "Pat" false) (mem "patBinders" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "childExprs" false) (mem "declBodies" false) (mem "DeclBody" true) (mem "firstExprLoc" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "againOnLines" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "startsUpper" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "lenKey" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ArgumentPlace" true) (mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "tcLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false) (mem "last" false) (mem "sort" false) (mem "sortOn" false) (mem "unique" false) (mem "uniqueOn" false) (mem "zipWith" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "stripPrefix" false))))
(DData Private "Located" () ((variant "Located" (ConNamed (field "clIndex" (TyCon "Int")) (field "clStart" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "clTypes" (TyCon "Clash")) (field "clReport" (TyCon "TcDiag"))))) ())
(DTypeSig false "helpOf" (TyFun (TyCon "Located") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "helpOf" ((PVar "c")) (EBlock (DoLet false false (PCon "TcDiag" PWild PWild PWild PWild (PVar "help") PWild PWild) (EFieldAccess (EVar "c") "clReport")) (DoExpr (EVar "help"))))
(DTypeSig true "reportsByCause" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BinderId") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))))
(DFunDef false "reportsByCause" ((PVar "importedIntOf") (PVar "performing") (PVar "decls") (PVar "diags")) (EMatch (EApp (EApp (EVar "clashesOf") (ELit (LInt 0))) (EVar "diags")) (arm (PList) () (EVar "diags")) (arm (PVar "clashes") () (EBlock (DoLet false false (PVar "causes") (EApp (EApp (EVar "causesAt") (EVar "decls")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart"))) (EVar "clashes")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "placed") (EVar "causes")) (EVar "clashes"))) (DoLet false false (PVar "swaps") (EApp (EVar "swapsIn") (EVar "rows"))) (DoLet false false (PVar "reports") (EApp (EApp (EApp (EVar "fold") (EVar "noteGroup")) (EVar "Map.empty")) (EApp (EApp (EVar "flatMap") (EVar "byDiagnosis")) (EApp (EApp (EApp (EVar "grouped") (EVar "decls")) (EVar "rows")) (EVar "swaps"))))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "noteImportedInt") (EVar "importedIntOf")) (EVar "causes"))) (EVar "Map.empty")) (EVar "clashes"))) (DoLet false false (PVar "oneType") (EApp (EApp (EVar "usedAgain") (EVar "performing")) (EVar "decls"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "noteOneType") (EVar "oneType")) (EVar "causes"))) (EVar "imported")) (EVar "clashes"))) (DoLet false false (PVar "helps") (EApp (EApp (EApp (EVar "fold") (EVar "noteSwap")) (EVar "named")) (EVar "swaps"))) (DoExpr (EApp (EApp (EApp (EVar "withReports") (EVar "reports")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "withHelps") (EVar "helps")) (ELit (LInt 0))) (EVar "diags"))))))))
(DTypeSig false "usedAgain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BinderId") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "usedAgain" ((PList) PWild) (EVar "omEmpty"))
(DFunDef false "usedAgain" ((PVar "performing") (PVar "decls")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "n"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (EVar "n")) (EVar "acc")))) (EVar "omEmpty")) (EVar "performing"))) (DoLet false true (PVar "addUse") (ELam ((PVar "acc")) (ELam ((PVar "key")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "key")) (ELit (LInt 1))) (EVar "acc"))))) (DoLet false true (PVar "usesIn") (ELam ((PVar "acc")) (ELam ((PVar "e")) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "names")))) (EApp (EApp (EVar "addUse") (EVar "acc")) (EVar "key"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "usesIn")) (EVar "here")) (EApp (EVar "childExprs") (EVar "e")))))))) (DoLet false false (PVar "uses") (EApp (EApp (EApp (EVar "fold") (EVar "usesIn")) (EVar "Map.empty")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "map") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EVar "body"))) (EApp (EVar "declBodies") (EVar "d"))))) (EVar "decls")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "n"))) (EIf (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "Map.get") (EApp (EVar "localBinding") (EVar "b"))) (EVar "uses"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (EVar "n")) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "performing")))))
(DTypeSig false "noteOneType" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Located") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")))))))
(DFunDef false "noteOneType" ((PVar "oneType") (PVar "causes") (PVar "helps") (PVar "c")) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EApp (EVar "omLookup") (EVar "b")) (EVar "oneType"))) (arm PWild () (EVar "None"))))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (EVar "named")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes")))) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EApp (EVar "performingLocalHelp") (EVar "n"))) (EVar "helps"))) (arm (PCon "None") () (EVar "helps"))))))
(DTypeSig true "importedInt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "importedInt" ((PVar "mctx") (PVar "seed") (PVar "n")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "seed") "msImportedValues")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))) (arm (PTuple (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) (PCon "Some" (PVar "mid"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "isBuiltin") (ELit (LString "Int"))) (EVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "stdlibOwnsModule") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")))))) (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))
(DTypeSig false "isBuiltin" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isBuiltin" ((PVar "n") (PVar "t")) (EBinOp "==" (EApp (EVar "shapeKey") (EVar "t")) (EApp (EVar "shapeKey") (EApp (EVar "tconBuiltin") (EVar "n")))))
(DTypeSig false "noteImportedInt" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Located") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")))))))
(DFunDef false "noteImportedInt" ((PVar "importedIntOf") (PVar "causes") (PVar "helps") (PVar "c")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EApp (EVar "stripPrefix") (EVar "globalMark")) (EVar "b"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes"))))) (DoLet false false (PVar "imported") (EApp (EApp (EVar "findMap") (ELam ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (ETuple (EVar "n") (EVar "mid")))) (EApp (EVar "importedIntOf") (EVar "n"))))) (EVar "bound"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "c") "clTypes") (EVar "imported")) (arm (PTuple (PCon "Mismatched" (PVar "a") (PVar "b") PWild) (PCon "Some" (PTuple (PVar "n") (PVar "mid")))) ((GBool (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "isBuiltin") (ELit (LString "Int"))) (EVar "a")) (EApp (EApp (EVar "isBuiltin") (ELit (LString "Float"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "isBuiltin") (ELit (LString "Float"))) (EVar "a")) (EApp (EApp (EVar "isBuiltin") (ELit (LString "Int"))) (EVar "b")))))) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EApp (EApp (EVar "exportedIntHelp") (EVar "n")) (EVar "mid"))) (EVar "helps"))) (arm PWild () (EVar "helps"))))))
(DTypeSig false "withHelps" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "withHelps" (PWild PWild (PList)) (EListLit))
(DFunDef false "withHelps" ((PVar "helps") (PVar "i") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") PWild PWild (PVar "behind")) (EVar "d")) (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "helps")) (arm (PCon "None") () (EVar "d")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EVar "msg")) (EApp (EVar "Some") (EVar "help"))) (EVar "None")) (EVar "behind"))))) (DoExpr (EBinOp "::" (EVar "here") (EApp (EApp (EApp (EVar "withHelps") (EVar "helps")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig false "clashesOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "Located")))))
(DFunDef false "clashesOf" (PWild (PList)) (EListLit))
(DFunDef false "clashesOf" ((PVar "i") (PCons (PVar "d") (PVar "rest"))) (EMatch (EVar "d") (arm (PCon "TcDiag" PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) PWild PWild PWild (PCon "TcClash" (PVar "types"))) () (EBinOp "::" (ERecordCreate "Located" ((fa "clIndex" (EVar "i")) (fa "clStart" (ETuple (EVar "line") (EVar "col"))) (fa "clTypes" (EVar "types")) (fa "clReport" (EVar "d")))) (EApp (EApp (EVar "clashesOf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "clashesOf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))
(DTypeSig false "byDiagnosis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Located") (TyCon "Nearness"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Located") (TyCon "Nearness"))))))
(DFunDef false "byDiagnosis" ((PVar "members")) (EBlock (DoLet false true (PVar "note") (ELam ((PVar "acc")) (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "helpOf") (EApp (EVar "fst") (EVar "m")))) (EListLit (EVar "m"))) (EVar "acc"))))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (EVar "note")) (EVar "Map.empty")) (EVar "members"))) (DoLet false false (PVar "diagnoses") (EApp (EApp (EVar "filter") (EVar "isSome")) (EApp (EVar "Map.keys") (EVar "groups")))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "length") (EVar "diagnoses")) (ELit (LInt 1))) (EApp (EVar "Map.values") (EVar "groups")) (EListLit (EVar "members"))))))
(DData Private "Standing" () ((variant "LeftOut" (ConPos)) (variant "StandsFor" (ConPos (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig false "withReports" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "withReports" (PWild PWild (PList)) (EListLit))
(DFunDef false "withReports" ((PVar "reports") (PVar "i") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PVar "later") (EApp (EApp (EApp (EVar "withReports") (EVar "reports")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "reports")) (arm (PCon "None") () (EBinOp "::" (EVar "d") (EVar "later"))) (arm (PCon "Some" (PCon "LeftOut")) () (EVar "later")) (arm (PCon "Some" (PCon "StandsFor" (PVar "others") (PVar "otherHelp"))) () (EBlock (DoLet false false (PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") PWild) (EVar "d")) (DoLet false true (PVar "lineOf") (ELam ((PVar "r")) (EApp (EApp (EVar "map") (ELam ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))) (EApp (EVar "tcLoc") (EVar "r"))))) (DoLet false false (PVar "lines") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "others") (EApp (EVar "filterMap") (EVar "lineOf"))) (EApp (EVar "filter") (ELam ((PVar "l")) (EBinOp "/=" (EApp (EVar "Some") (EVar "l")) (EApp (EVar "lineOf") (EVar "d")))))) (EVar "unique")) (EVar "sort"))) (DoLet false false (PVar "behind") (EIf (EApp (EVar "isEmpty") (EVar "others")) (EVar "TcAlone") (EApp (EApp (EVar "TcAlsoAt") (EApp (EVar "againOnLines") (EVar "lines"))) (EVar "others")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EVar "msg")) (EApp (EApp (EVar "orElse") (EVar "help")) (EVar "otherHelp"))) (EVar "fix")) (EVar "behind")) (EVar "later")))))))))
(DData Private "Nearness" () ((variant "InBinding" (ConPos)) (variant "AtUse" (ConPos)) (variant "AtCall" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Nearness")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InBinding") (PCon "InBinding")) () (EVar "True")) (arm (PTuple (PCon "AtUse") (PCon "AtUse")) () (EVar "True")) (arm (PTuple (PCon "AtCall") (PCon "AtCall")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Nearness")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InBinding") (PCon "InBinding")) () (EVar "Eq")) (arm (PTuple (PCon "InBinding") (PCon "AtUse")) () (EVar "Lt")) (arm (PTuple (PCon "InBinding") (PCon "AtCall")) () (EVar "Lt")) (arm (PTuple (PCon "AtUse") (PCon "InBinding")) () (EVar "Gt")) (arm (PTuple (PCon "AtUse") (PCon "AtUse")) () (EVar "Eq")) (arm (PTuple (PCon "AtUse") (PCon "AtCall")) () (EVar "Lt")) (arm (PTuple (PCon "AtCall") (PCon "InBinding")) () (EVar "Gt")) (arm (PTuple (PCon "AtCall") (PCon "AtUse")) () (EVar "Gt")) (arm (PTuple (PCon "AtCall") (PCon "AtCall")) () (EVar "Eq"))))))
(DTypeSig false "noteGroup" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Located") (TyCon "Nearness"))) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")))))
(DFunDef false "noteGroup" ((PVar "reports") (PVar "members")) (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "c") (PVar "nearness"))) (ETuple (EVar "nearness") (EFieldAccess (EVar "c") "clStart")))) (EVar "members")) (arm (PCons (PTuple (PVar "nearest") PWild) (PAs "rest" (PCons PWild PWild))) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "rest"))) (DoLet false true (PVar "helpThere") (ELam ((PVar "c")) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "clStart") (EFieldAccess (EVar "nearest") "clStart")) (EApp (EVar "helpOf") (EVar "c")) (EVar "None")))) (DoLet false false (PVar "elsewhere") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "others") (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "/=" (EFieldAccess (EVar "c") "clStart") (EFieldAccess (EVar "nearest") "clStart"))))) (EApp (EVar "uniqueOn") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart")))) (EApp (EVar "sortOn") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart")))) (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clReport"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EVar "LeftOut")) (EVar "acc")))) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "nearest") "clIndex")) (EApp (EApp (EVar "StandsFor") (EVar "elsewhere")) (EApp (EApp (EVar "findMap") (EVar "helpThere")) (EVar "others")))) (EVar "reports"))) (EVar "others"))))) (arm PWild () (EVar "reports"))))
(DData Private "Cause" () ((variant "Bound" (ConPos (TyCon "String"))) (variant "Within" (ConPos (TyCon "String"))) (variant "Applied" (ConPos (TyCon "String"))) (variant "Argument" (ConPos (TyCon "String"))) (variant "Result" (ConPos (TyCon "String"))) (variant "Callee" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Cause")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Bound" (PVar "$der$a0")) (PCon "Bound" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Within" (PVar "$der$a0")) (PCon "Within" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Applied" (PVar "$der$a0")) (PCon "Applied" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Argument" (PVar "$der$a0")) (PCon "Argument" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Result" (PVar "$der$a0")) (PCon "Result" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Callee" (PVar "$der$a0")) (PCon "Callee" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "causesAt" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))))))
(DFunDef false "causesAt" ((PVar "decls") (PVar "wanted")) (EBlock (DoLet false false (PVar "sites") (ERecordCreate "Sites" ((fa "siWanted" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "at")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "startKey") (EVar "at"))) (ELit LUnit)) (EVar "acc")))) (EVar "omEmpty")) (EVar "wanted"))) (fa "siCauses" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "siBinders" (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EApp (EApp (EVar "each") (EApp (EVar "walkBody") (EVar "sites"))) (EApp (EVar "declBodies") (EVar "d"))))) (EVar "decls"))) (DoExpr (EFieldAccess (EFieldAccess (EVar "sites") "siCauses") "value"))))
(DData Private "Sites" () ((variant "Sites" (ConNamed (field "siWanted" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "siCauses" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))))) (field "siBinders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause")))))))) ())
(DTypeSig false "startKey" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "String")))
(DFunDef false "startKey" ((PTuple (PVar "line") (PVar "col"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ""))))
(DTypeSig false "walkBody" (TyFun (TyCon "Sites") (TyFun (TyCon "DeclBody") (TyCon "Unit"))))
(DFunDef false "walkBody" ((PVar "sites") (PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EVar "owner") (arm (PCon "OwnerClause" (PVar "name") (PVar "ps")) () (EApp (EApp (EApp (EApp (EVar "walkClause") (EVar "sites")) (EApp (EVar "globalBinding") (EVar "name"))) (EVar "ps")) (EVar "body"))) (arm (PCon "OwnerLetGroup" (PVar "name") (PVar "ps")) () (EApp (EApp (EApp (EApp (EVar "walkClause") (EVar "sites")) (EApp (EVar "globalBinding") (EVar "name"))) (EVar "ps")) (EVar "body"))) (arm PWild () (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "body")))))
(DTypeSig false "walkClause" (TyFun (TyCon "Sites") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "walkClause" ((PVar "sites") (PVar "binding") (PVar "ps") (PVar "body")) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "bindFrom") (EVar "sites")) (EListLit (EApp (EVar "Within") (EVar "binding"))))) (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit (EApp (EVar "Within") (EVar "binding")))) (EVar "body")))))
(DTypeSig false "bindFrom" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "bindFrom" ((PVar "sites") (PVar "causes") (PVar "p")) (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "b"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sites") "siBinders")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (EVar "causes")) (EUnOp "!" (EFieldAccess (EVar "sites") "siBinders")))))) (EApp (EVar "patBinders") (EVar "p"))))
(DTypeSig false "globalBinding" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "globalBinding" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "globalMark"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig false "globalMark" (TyCon "String"))
(DFunDef false "globalMark" () (ELit (LString "g:")))
(DTypeSig false "namesConstructor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "namesConstructor" ((PVar "binding")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "startsUpper")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "stripPrefix") (EVar "globalMark")) (EVar "binding"))) (EBinOp "<<" (EVar "last") (EApp (EVar "split") (ELit (LString ".")))))))
(DTypeSig true "localBinding" (TyFun (TyCon "BinderId") (TyCon "String")))
(DFunDef false "localBinding" ((PCon "BinderId" (PVar "m") (PVar "i"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "walk" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walk" ((PVar "sites") (PVar "result") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "note") (EVar "sites")) (EVar "e")) (EBinOp "++" (EVar "result") (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EVar "walkInside") (EVar "sites")) (EVar "result")) (EApp (EVar "stripLocE") (EVar "e"))))))
(DTypeSig false "walkInside" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EDoOrigin" PWild (PVar "inner"))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "inner")))
(DFunDef false "walkInside" ((PVar "sites") PWild (PAs "e" (PCon "EApp" PWild PWild))) (EApp (EApp (EApp (EVar "walkCall") (EVar "sites")) (EApp (EVar "argumentCauses") (EVar "e"))) (EVar "e")))
(DFunDef false "walkInside" ((PVar "sites") PWild (PCon "ELam" (PVar "ps") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "bindFrom") (EVar "sites")) (EListLit))) (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "body")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "ELet" PWild PWild (PVar "p") (PVar "rhs") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkBinding") (EVar "sites")) (EVar "p")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "body")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "LetBind" PWild (PVar "clauses") PWild (PVar "b"))) (EApp (EApp (EVar "each") (ELam ((PCon "FunClause" (PVar "ps") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EVar "walkClause") (EVar "sites")) (EApp (EVar "localBinding") (EVar "b"))) (EVar "ps")) (EVar "rhs")))) (EVar "clauses")))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "body")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EMatch" (PVar "scrutinee") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "scrutinee"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "Arm" (PVar "p") (PVar "guards") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "sites")) (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "scrutinee"))) (EVar "p"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkGuard") (EVar "sites"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "body")))))) (EVar "arms")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "f")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EVar "each") (ELam ((PCon "GuardArm" (PVar "guards") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "walkGuard") (EVar "sites"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "body")))))) (EVar "arms")))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "walkStmts") (EVar "sites")) (EVar "result")) (EVar "stmts")))
(DFunDef false "walkInside" ((PVar "sites") PWild (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EVar "walkStmts") (EVar "sites")) (EListLit)) (EVar "stmts")))
(DFunDef false "walkInside" ((PVar "sites") PWild (PVar "e")) (EApp (EApp (EVar "each") (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit))) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "walkCall" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walkCall" ((PVar "sites") (PVar "callee") (PVar "call")) (ELetGroup ((lgb "go" (clause ((PCon "EApp" (PVar "f") (PVar "x"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "callee")) (EVar "x"))))) (clause ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause ((PVar "e")) (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "e"))))))) (EApp (EVar "go") (EVar "call"))))
(DTypeSig false "walkGuard" (TyFun (TyCon "Sites") (TyFun (TyCon "Guard") (TyCon "Unit"))))
(DFunDef false "walkGuard" ((PVar "sites") (PCon "GBool" (PVar "c"))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "c")))
(DFunDef false "walkGuard" ((PVar "sites") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EApp (EVar "walkBinding") (EVar "sites")) (EVar "p")) (EVar "e")))
(DTypeSig false "walkBinding" (TyFun (TyCon "Sites") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walkBinding" ((PVar "sites") (PVar "p") (PVar "rhs")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "sites")) (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "rhs"))) (EVar "p")))))
(DTypeSig false "walkStmts" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Unit")))))
(DFunDef false "walkStmts" ((PVar "sites") (PVar "result") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "e"))) (clause ((PCons (PVar "stmt") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "walkStmt") (EVar "sites")) (EVar "stmt"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "stmts"))))
(DTypeSig false "walkStmt" (TyFun (TyCon "Sites") (TyFun (TyCon "DoStmt") (TyCon "Unit"))))
(DFunDef false "walkStmt" ((PVar "sites") (PCon "DoExpr" (PVar "e"))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "e")))
(DFunDef false "walkStmt" ((PVar "sites") (PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EApp (EVar "walkBinding") (EVar "sites")) (EVar "p")) (EVar "e")))
(DFunDef false "walkStmt" ((PVar "sites") (PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "walkBinding") (EVar "sites")) (EVar "p")) (EVar "e")))
(DFunDef false "walkStmt" ((PVar "sites") (PCon "DoAssign" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "e")))
(DTypeSig false "note" (TyFun (TyCon "Sites") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "sites") (PVar "e") (PVar "causes")) (EMatch (EApp (EVar "firstExprLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "causes"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "startKey") (ETuple (EVar "line") (EVar "col")))) (EFieldAccess (EVar "sites") "siWanted"))))) (EBlock (DoLet false false (PVar "key") (EApp (EVar "startKey") (ETuple (EVar "line") (EVar "col")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sites") "siCauses")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "++" (EVar "causes") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "sites") "siCauses")))))) (EUnOp "!" (EFieldAccess (EVar "sites") "siCauses"))))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "valueCauses" (TyFun (TyCon "Sites") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Cause")))))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "ELoc" PWild (PVar "inner"))) (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "inner")))
(DFunDef false "valueCauses" (PWild (PAs "e" (PCon "EApp" PWild PWild))) (EBinOp "++" (EApp (EVar "headCauses") (EVar "e")) (EApp (EApp (EVar "map") (EVar "Result")) (EApp (EVar "callsOf") (EVar "e")))))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "a")) (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "b"))))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "valueCauses") (EVar "sites"))) (EVar "es")))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "valueCauses") (EVar "sites"))) (EVar "es")))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "valueCauses") (EVar "sites"))) (EVar "es")))
(DFunDef false "valueCauses" ((PVar "sites") (PVar "e")) (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" (PVar "binding")) ((GBool (EApp (EVar "namesConstructor") (EVar "binding")))) (EListLit)) (arm (PCon "Some" (PVar "binding")) () (EBinOp "::" (EApp (EVar "Bound") (EVar "binding")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "binding")) (EUnOp "!" (EFieldAccess (EVar "sites") "siBinders")))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "argumentCauses" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Cause"))))
(DFunDef false "argumentCauses" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EApp (EVar "headCauses") (EVar "e")) (EApp (EApp (EVar "map") (EVar "Callee")) (EApp (EVar "toList") (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EApp (EVar "fst") (EApp (EVar "appSpineExpr") (EVar "e")))))))) (EApp (EApp (EVar "map") (EVar "Argument")) (EApp (EVar "callsOf") (EVar "e")))))
(DTypeSig false "callsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "callsOf" ((PVar "e")) (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "callKey")) (EApp (EVar "firstExprLoc") (EVar "e")))))
(DTypeSig false "callKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "callKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EApp (EVar "startKey") (ETuple (EVar "line") (EVar "col"))))
(DTypeSig false "headCauses" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Cause"))))
(DFunDef false "headCauses" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "headCauses") (EVar "f")))
(DFunDef false "headCauses" ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "headCauses") (EVar "inner")))
(DFunDef false "headCauses" ((PVar "e")) (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" (PVar "binding")) () (EListLit (EApp (EVar "Applied") (EVar "binding")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "occurrence" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "occurrence" ((PCon "ERef" (PVar "n") (PVar "ref"))) (EApp (EVar "Some") (EApp (EApp (EVar "bindingOf") (EVar "n")) (EVar "ref"))))
(DFunDef false "occurrence" ((PCon "EDictAt" (PVar "n") (PVar "ref") PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "bindingOf") (EVar "n")) (EVar "ref"))))
(DFunDef false "occurrence" ((PCon "EVar" (PVar "n"))) (EApp (EVar "Some") (EApp (EVar "globalBinding") (EVar "n"))))
(DFunDef false "occurrence" (PWild) (EVar "None"))
(DTypeSig false "bindingOf" (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "String"))))
(DFunDef false "bindingOf" (PWild (PCon "Local" (PVar "b"))) (EApp (EVar "localBinding") (EVar "b")))
(DFunDef false "bindingOf" ((PVar "n") (PCon "Global" PWild)) (EApp (EVar "globalBinding") (EVar "n")))
(DData Private "Placed" () ((variant "Placed" (ConPos (TyCon "Located") (TyApp (TyCon "List") (TyCon "Cause")) (TyCon "String")))) ())
(DTypeSig false "placed" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyCon "List") (TyCon "Located")) (TyApp (TyCon "List") (TyCon "Placed")))))
(DFunDef false "placed" ((PVar "causes") (PVar "clashes")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EBinOp "<<" (EVar "pairKey") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clTypes")))) (EVar "clashes"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "Placed") (EVar "c")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes")))) (EApp (EApp (EVar "typesKey") (EVar "pairs")) (EFieldAccess (EVar "c") "clTypes"))))) (EVar "clashes")))))
(DTypeSig false "grouped" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyFun (TyApp (TyCon "List") (TyCon "Swap")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Located") (TyCon "Nearness"))))))))
(DFunDef false "grouped" ((PVar "decls") (PVar "rows") (PVar "swaps")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "declaredTypes") (EVar "decls"))) (DoLet false false (PVar "faulty") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "withinKeys")) (EVar "rows"))) (EVar "omEmpty"))) (DoLet false false (PVar "misplaced") (EApp (EApp (EApp (EVar "fold") (EVar "swapKeys")) (EApp (EVar "misplacedKeys") (EVar "rows"))) (EVar "swaps"))) (DoLet false false (PVar "keyed") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rowKeys") (EVar "own")) (EVar "faulty")) (EVar "misplaced"))) (EVar "rows"))) (DoLet false false (PVar "called") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "appliedKeys")) (EVar "rows"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "joinedByKey") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "row") (PVar "keys")) (ETuple (EApp (EApp (EVar "nearness") (EVar "called")) (EVar "row")) (EVar "keys")))) (EVar "rows")) (EVar "keyed"))))))
(DTypeSig false "rowKeys" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rowKeys" ((PVar "own") (PVar "faulty") (PVar "misplaced") (PVar "row")) (EBlock (DoLet false false (PCon "Placed" (PVar "c") (PVar "causes") (PVar "types")) (EVar "row")) (DoLet false false (PVar "missing") (EMatch (EFieldAccess (EVar "c") "clTypes") (arm (PCon "MissingImpl" PWild (PCons (PVar "t") PWild)) ((GBool (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "own")))) (EApp (EVar "headTyconNameMono") (EVar "t"))))) (EListLit (EVar "types"))) (arm (PCon "AmbiguousGoal" PWild PWild) () (EListLit (EVar "types"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " is "))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))))) (arm PWild () (EVar "None"))))) (EVar "causes"))) (DoLet false false (PVar "applied") (EApp (EApp (EVar "filter") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "faulty")))) (EApp (EVar "appliedKeys") (EVar "row")))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EFieldAccess (EVar "c") "clIndex")) (EVar "misplaced")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "missing") (EVar "bound")) (EApp (EVar "withinKeys") (EVar "row"))) (EVar "applied")) (EVar "moved")))))
(DTypeSig false "nearness" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Placed") (TyTuple (TyCon "Located") (TyCon "Nearness")))))
(DFunDef false "nearness" ((PVar "called") (PVar "row")) (EBlock (DoLet false false (PCon "Placed" (PVar "c") (PVar "causes") PWild) (EVar "row")) (DoLet false false (PVar "isCall") (EApp (EApp (EVar "anyList") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Result" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "causes"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "called")))) (EApp (EVar "withinKeys") (EVar "row"))) (ETuple (EVar "c") (EVar "InBinding")) (EIf (EVar "isCall") (ETuple (EVar "c") (EVar "AtCall")) (ETuple (EVar "c") (EVar "AtUse")))))))
(DData Private "Side" () ((variant "Side" (ConNamed (field "sdError" (TyCon "Int")) (field "sdStart" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "sdCallee" (TyApp (TyCon "Option") (TyCon "String"))) (field "sdCall" (TyCon "String")) (field "sdWanted" (TyCon "Mono")) (field "sdGiven" (TyApp (TyCon "Option") (TyCon "Mono")))))) ())
(DTypeSig false "argumentSides" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "Side"))))
(DFunDef false "argumentSides" ((PCon "Placed" (PVar "c") (PVar "causes") PWild)) (EMatch (EFieldAccess (EVar "c") "clTypes") (arm (PCon "Mismatched" (PVar "a") (PVar "b") (PVar "place")) () (EBlock (DoLet false false (PTuple (PVar "wanted") (PVar "given")) (EApp (EApp (EApp (EVar "option") (ETuple (EVar "a") (EVar "b"))) (ELam ((PVar "p")) (ETuple (EFieldAccess (EVar "p") "apWanted") (EFieldAccess (EVar "p") "apGiven")))) (EVar "place"))) (DoLet false true (PVar "sideOf") (ELam ((PVar "call")) (ELam ((PVar "t")) (ELam ((PVar "known")) (ERecordCreate "Side" ((fa "sdError" (EFieldAccess (EVar "c") "clIndex")) (fa "sdStart" (EFieldAccess (EVar "c") "clStart")) (fa "sdCallee" (EApp (EApp (EVar "findMap") (EVar "calleeOf")) (EVar "causes"))) (fa "sdCall" (EVar "call")) (fa "sdWanted" (EVar "t")) (fa "sdGiven" (EVar "known")))))))) (DoLet false false (PVar "ownCall") (EApp (EApp (EVar "andThen") (EVar "place")) (ELam ((PVar "p")) (EApp (EApp (EVar "map") (EVar "callKey")) (EFieldAccess (EVar "p") "apCall"))))) (DoLet false true (PVar "argumentOf") (ELam ((PVar "call")) (EMatch (EVar "ownCall") (arm (PCon "Some" (PVar "own")) ((GBool (EBinOp "/=" (EVar "own") (EVar "call")))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "sideOf") (EVar "call")) (EVar "wanted")) (EApp (EVar "Some") (EVar "given")))))))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (ETuple (EVar "cause") (EApp (EVar "normalize") (EVar "given"))) (arm (PTuple (PCon "Argument" (PVar "call")) PWild) () (EApp (EVar "argumentOf") (EVar "call"))) (arm (PTuple (PCon "Result" (PVar "call")) (PCon "TFun" (PVar "t") PWild PWild)) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "sideOf") (EVar "call")) (EVar "t")) (EVar "None")))) (arm PWild () (EVar "None"))))) (EVar "causes"))))) (arm PWild () (EListLit))))
(DData Private "Swap" () ((variant "Swap" (ConNamed (field "swFirst" (TyCon "Side")) (field "swSecond" (TyCon "Side"))))) ())
(DTypeSig false "calleeOf" (TyFun (TyCon "Cause") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "calleeOf" ((PCon "Callee" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "calleeOf" (PWild) (EVar "None"))
(DTypeSig false "swapsIn" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyCon "Swap"))))
(DFunDef false "swapsIn" ((PVar "rows")) (EApp (EApp (EVar "flatMap") (EVar "swapOf")) (EApp (EVar "byCall") (EVar "rows"))))
(DTypeSig false "swapOf" (TyFun (TyApp (TyCon "List") (TyCon "Side")) (TyApp (TyCon "List") (TyCon "Swap"))))
(DFunDef false "swapOf" ((PVar "sides")) (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "sdStart"))) (EVar "sides")) (arm (PList (PVar "a") (PVar "b")) () (EMatch (ETuple (EFieldAccess (EVar "a") "sdGiven") (EFieldAccess (EVar "b") "sdGiven")) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "y"))) () (EBlock (DoLet false false (PVar "reversed") (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EApp (EVar "isFunction") (EFieldAccess (EVar "a") "sdWanted")) (EApp (EVar "isFunction") (EFieldAccess (EVar "b") "sdWanted"))) (EBinOp "==" (EApp (EVar "isFunction") (EVar "x")) (EApp (EVar "isFunction") (EFieldAccess (EVar "b") "sdWanted")))) (EBinOp "==" (EApp (EVar "isFunction") (EVar "y")) (EApp (EVar "isFunction") (EFieldAccess (EVar "a") "sdWanted"))))) (DoLet false false (PTuple (PVar "wanted") (PVar "value")) (EIf (EApp (EVar "isFunction") (EVar "x")) (ETuple (EFieldAccess (EVar "a") "sdWanted") (EVar "y")) (ETuple (EFieldAccess (EVar "b") "sdWanted") (EVar "x")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EVar "reversed") (EApp (EVar "isSome") (EApp (EVar "headTyconNameMono") (EVar "value")))) (EApp (EVar "not") (EApp (EApp (EVar "typesClash") (EVar "wanted")) (EVar "value")))) (EListLit (ERecordCreate "Swap" ((fa "swFirst" (EVar "a")) (fa "swSecond" (EVar "b"))))) (EListLit))))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))
(DTypeSig false "isFunction" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isFunction" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "swapKeys" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Swap") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "swapKeys" ((PVar "keys") (PRec "Swap" ((rf "swFirst" None) (rf "swSecond" None)) false)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "s") "sdError")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "sdCall"))) (ELit (LString " swapped"))))) (EVar "acc")))) (EVar "keys")) (EListLit (EVar "swFirst") (EVar "swSecond"))))
(DTypeSig false "noteSwap" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Swap") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "noteSwap" ((PVar "helps") (PRec "Swap" ((rf "swFirst" None) (rf "swSecond" None)) false)) (EBlock (DoLet false false (PVar "help") (EApp (EApp (EVar "swappedArgumentsHelp") (EFieldAccess (EVar "swFirst") "sdCallee")) (EApp (EVar "isFunction") (EFieldAccess (EVar "swFirst") "sdWanted")))) (DoExpr (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "swFirst") "sdError")) (EVar "help")) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "swSecond") "sdError")) (EVar "help")) (EVar "helps"))))))
(DTypeSig false "byCall" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Side")))))
(DFunDef false "byCall" ((PVar "rows")) (EApp (EVar "Map.values") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "s") "sdCall")) (EListLit (EVar "s"))) (EVar "acc")))) (EVar "Map.empty")) (EApp (EApp (EVar "flatMap") (EVar "argumentSides")) (EVar "rows")))))
(DTypeSig false "misplacedKeys" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "misplacedKeys" ((PVar "rows")) (EBlock (DoLet false true (PVar "keysOf") (ELam ((PRec "SideKeys" ((rf "side" None) (rf "wanted" None) (rf "given" None)) false)) (ETuple (EFieldAccess (EVar "side") "sdError") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "side") "sdCall"))) (ELit (LString " places "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))) (EBinOp "::" (EVar "wanted") (EApp (EVar "toList") (EVar "given"))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "keys"))) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "i")) (EVar "keys")) (EVar "acc")))) (EVar "Map.empty")) (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EBinOp "<<" (EApp (EVar "map") (EVar "keysOf")) (EVar "outOfPlace")) (EVar "sideKeys"))) (EApp (EVar "byCall") (EVar "rows")))))))
(DData Private "SideKeys" () ((variant "SideKeys" (ConNamed (field "side" (TyCon "Side")) (field "wanted" (TyCon "String")) (field "given" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "sideKeys" (TyFun (TyApp (TyCon "List") (TyCon "Side")) (TyApp (TyCon "List") (TyCon "SideKeys"))))
(DFunDef false "sideKeys" ((PVar "sides")) (EBlock (DoLet false true (PVar "alike") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "Some") (EApp (EVar "shapeKey") (EFieldAccess (EVar "s") "sdWanted"))) (EApp (EApp (EVar "map") (EVar "shapeKey")) (EFieldAccess (EVar "s") "sdGiven"))))) (DoLet false false (PVar "keyOf") (EIf (EApp (EApp (EVar "any") (EVar "alike")) (EVar "sides")) (EVar "wholeKey") (EVar "shapeKey"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "SideKeys") (EVar "s")) (EApp (EVar "keyOf") (EFieldAccess (EVar "s") "sdWanted"))) (EApp (EApp (EVar "map") (EVar "keyOf")) (EFieldAccess (EVar "s") "sdGiven"))))) (EVar "sides")))))
(DTypeSig false "outOfPlace" (TyFun (TyApp (TyCon "List") (TyCon "SideKeys")) (TyApp (TyCon "List") (TyCon "SideKeys"))))
(DFunDef false "outOfPlace" ((PVar "sides")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "Set.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "wanted"))) (EVar "sides")))) (DoLet false false (PVar "given") (EApp (EVar "Set.fromList") (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "given"))) (EVar "sides")))) (DoLet false false (PVar "isShort") (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EApp (EVar "isNone") (EFieldAccess (EVar "s") "given")))) (EVar "sides"))) (DoLet false true (PVar "fits") (ELam ((PVar "s")) (EMatch (EFieldAccess (EAnnot (EVar "s") (TyCon "SideKeys")) "given") (arm (PCon "None") () (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "s") "wanted")) (EVar "given"))) (arm (PCon "Some" (PVar "t")) () (EBinOp "&&" (EApp (EApp (EVar "Set.has") (EVar "t")) (EVar "wanted")) (EBinOp "||" (EVar "isShort") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "s") "wanted")) (EVar "given")))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (EVar "fits")) (EVar "sides"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "length") (EVar "kept")) (EApp (EVar "length") (EVar "sides"))) (EVar "sides") (EApp (EVar "outOfPlace") (EVar "kept"))))))
(DTypeSig false "withinKeys" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "withinKeys" ((PCon "Placed" PWild (PVar "causes") (PVar "types"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Within" (PVar "b")) () (EApp (EVar "Some") (EApp (EApp (EVar "withinKey") (EVar "types")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EVar "causes")))
(DTypeSig false "appliedKeys" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "appliedKeys" ((PCon "Placed" PWild (PVar "causes") (PVar "types"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Applied" (PVar "b")) () (EApp (EVar "Some") (EApp (EApp (EVar "withinKey") (EVar "types")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EVar "causes")))
(DTypeSig false "withinKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withinKey" ((PVar "types") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " has "))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))))
(DTypeSig false "typesKey" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Clash") (TyCon "String"))))
(DFunDef false "typesKey" (PWild (PCon "Mismatched" (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b")))
(DFunDef false "typesKey" (PWild (PCon "AmbiguousGoal" (PVar "iface") (PVar "args"))) (EBinOp "++" (EBinOp "++" (ELit (LString "several ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "goalKey") (EVar "iface")) (EVar "args")))) (ELit (LString ""))))
(DFunDef false "typesKey" ((PVar "pairs") (PCon "MissingImpl" (PVar "iface") (PVar "args"))) (EMatch (EVar "args") (arm (PList (PVar "t")) ((GBool (EBinOp "==" (EVar "iface") (ELit (LString "Num"))))) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "pairs")))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "mismatchKey") (EVar "t")) (EApp (EVar "tconBuiltin") (EVar "n"))))) (EListLit (ELit (LString "Int")) (ELit (LString "Float"))))) (arm (PList (PVar "only")) () (EVar "only")) (arm PWild () (EApp (EApp (EVar "goalKey") (EVar "iface")) (EVar "args"))))) (arm PWild () (EApp (EApp (EVar "goalKey") (EVar "iface")) (EVar "args")))))
(DTypeSig false "goalKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "goalKey" ((PVar "iface") (PVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "shapeKey")) (EVar "args"))))) (ELit (LString ""))))
(DTypeSig false "pairKey" (TyFun (TyCon "Clash") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pairKey" ((PCon "Mismatched" (PVar "a") (PVar "b") PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b"))))
(DFunDef false "pairKey" ((PCon "MissingImpl" PWild PWild)) (EVar "None"))
(DFunDef false "pairKey" ((PCon "AmbiguousGoal" PWild PWild)) (EVar "None"))
(DTypeSig false "mismatchKey" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String"))))
(DFunDef false "mismatchKey" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "ka") (PVar "kb")) (ETuple (EApp (EVar "shapeKey") (EVar "a")) (EApp (EVar "shapeKey") (EVar "b")))) (DoExpr (EIf (EBinOp "<" (EVar "ka") (EVar "kb")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ka"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "kb"))) (ELit (LString ""))) (EIf (EBinOp "<" (EVar "kb") (EVar "ka")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kb"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "ka"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "wholeKey") (EVar "a")))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EApp (EVar "wholeKey") (EVar "b")))) (ELit (LString ""))))))))
(DTypeSig false "wholeKey" (TyFun (TyCon "Mono") (TyCon "String")))
(DFunDef false "wholeKey" ((PVar "t")) (EApp (EApp (EApp (EVar "oblArgKeyNaming") (EApp (EVar "numberIn") (EVar "t"))) (EVar "intToString")) (EVar "t")))
(DTypeSig false "shapeKey" (TyFun (TyCon "Mono") (TyCon "String")))
(DFunDef false "shapeKey" ((PVar "t")) (ELetGroup ((lgb "number" (clause () (EApp (EVar "numberIn") (EVar "t")))) (lgb "go" (clause ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "++" (EBinOp "++" (ELit (LString "v")) (EApp (EVar "$core.display") (EApp (EVar "number") (EApp (EVar "tyvarId") (EVar "cell"))))) (ELit (LString ".")))) (arm (PCon "TCon" (PVar "n") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "n")))) (ELit (LString "")))) (arm (PCon "TRigid" (PVar "n")) () (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "n")))) (ELit (LString "")))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "a")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "b")))) (ELit (LString "")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "f")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "a")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "b")))) (ELit (LString "")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "go") (EVar "a"))) (arm (PCon "TEff" PWild) () (ELit (LString "e"))) (arm (PCon "TAuth" PWild) () (ELit (LString "i"))))))) (EApp (EVar "go") (EVar "t"))))
(DTypeSig false "numberIn" (TyFun (TyCon "Mono") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "numberIn" ((PVar "t")) (EBlock (DoLet false false (PVar "numbers") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam (PWild (PVar "old")) (EVar "old"))) (EVar "id")) (EApp (EVar "Map.size") (EVar "acc"))) (EVar "acc")))) (EVar "Map.empty")) (EApp (EVar "monoUnboundIds") (EVar "t")))) (DoExpr (ELam ((PVar "id")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "intToString")) (EApp (EApp (EVar "Map.get") (EVar "id")) (EVar "numbers")))))))
(DTypeSig false "declaredTypes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "declaredTypes" ((PVar "decls")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "declaredType")) (EVar "decls"))) (EVar "omEmpty")))
(DTypeSig false "declaredType" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declaredType" ((PRec "DData" ((rf "dataName" None)) true)) (EApp (EVar "Some") (EVar "dataName")))
(DFunDef false "declaredType" ((PRec "DNewtype" ((rf "newtypeName" None)) true)) (EApp (EVar "Some") (EVar "newtypeName")))
(DFunDef false "declaredType" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaredType") (EVar "d")))
(DFunDef false "declaredType" (PWild) (EVar "None"))
(DTypeSig false "joinedByKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "joinedByKey" ((PVar "rows")) (EBlock (DoLet false false (PTuple PWild (PVar "groups")) (EApp (EApp (EApp (EVar "fold") (EVar "addRow")) (ETuple (EVar "omEmpty") (EVar "Map.empty"))) (EApp (EVar "indexed") (EVar "rows")))) (DoExpr (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "reverseL") (EVar "fst"))) (EApp (EVar "Map.values") (EVar "groups"))))))
(DTypeSig false "addRow" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyTuple (TyCon "Int") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "String")))) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "addRow" ((PTuple (PVar "groupOf") (PVar "groups")) (PTuple (PVar "i") (PTuple (PVar "row") (PVar "keys")))) (EMatch (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "groupOf")))) (EVar "keys"))) (arm (PList) () (ETuple (EApp (EApp (EApp (EVar "pointed") (EVar "i")) (EVar "keys")) (EVar "groupOf")) (EApp (EApp (EApp (EVar "Map.insert") (EVar "i")) (ETuple (EListLit (EVar "row")) (EVar "keys"))) (EVar "groups")))) (arm (PCons (PVar "into") (PVar "others")) () (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EListLit))) (EApp (EApp (EVar "Map.get") (EVar "into")) (EVar "groups")))) (DoLet false false (PVar "absorbed") (EApp (EApp (EVar "filterMap") (ELam ((PVar "g")) (EApp (EApp (EVar "Map.get") (EVar "g")) (EVar "groups")))) (EVar "others"))) (DoLet false false (PVar "moved") (EBinOp "++" (EVar "keys") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "absorbed")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "pointed") (EVar "into")) (EVar "moved")) (EVar "groupOf")) (EBinOp "|>" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "g")) (EApp (EApp (EVar "Map.delete") (EVar "g")) (EVar "acc")))) (EVar "groups")) (EVar "others")) (EApp (EApp (EVar "Map.insert") (EVar "into")) (ETuple (EBinOp "::" (EVar "row") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "fst")) (EVar "absorbed")) (EApp (EVar "fst") (EVar "joined")))) (EBinOp "++" (EVar "moved") (EApp (EVar "snd") (EVar "joined"))))))))))))
(DTypeSig false "pointed" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "pointed" ((PVar "group") (PVar "keys") (PVar "groupOf")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "k")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "group")) (EVar "acc")))) (EVar "groupOf")) (EVar "keys")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "exportedIntHelp" false) (mem "performingLocalHelp" false) (mem "swappedArgumentsHelp" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "stdlibOwnsModule" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "appSpineExpr" false) (mem "occurrenceName" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconNameMono" false) (mem "monoUnboundIds" false) (mem "oblArgKeyNaming" false) (mem "tconBuiltin" false) (mem "typesClash" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ModuleSeed" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "BinderId" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "LetBind" true) (mem "Loc" true) (mem "NameRef" true) (mem "Pat" false) (mem "patBinders" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "childExprs" false) (mem "declBodies" false) (mem "DeclBody" true) (mem "firstExprLoc" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "againOnLines" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "startsUpper" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "lenKey" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ArgumentPlace" true) (mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "tcLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "indexed" false) (mem "last" false) (mem "sort" false) (mem "sortOn" false) (mem "unique" false) (mem "uniqueOn" false) (mem "zipWith" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "stripPrefix" false))))
(DData Private "Located" () ((variant "Located" (ConNamed (field "clIndex" (TyCon "Int")) (field "clStart" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "clTypes" (TyCon "Clash")) (field "clReport" (TyCon "TcDiag"))))) ())
(DTypeSig false "helpOf" (TyFun (TyCon "Located") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "helpOf" ((PVar "c")) (EBlock (DoLet false false (PCon "TcDiag" PWild PWild PWild PWild (PVar "help") PWild PWild) (EFieldAccess (EVar "c") "clReport")) (DoExpr (EVar "help"))))
(DTypeSig true "reportsByCause" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BinderId") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag")))))))
(DFunDef false "reportsByCause" ((PVar "importedIntOf") (PVar "performing") (PVar "decls") (PVar "diags")) (EMatch (EApp (EApp (EVar "clashesOf") (ELit (LInt 0))) (EVar "diags")) (arm (PList) () (EVar "diags")) (arm (PVar "clashes") () (EBlock (DoLet false false (PVar "causes") (EApp (EApp (EVar "causesAt") (EVar "decls")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart"))) (EVar "clashes")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "placed") (EVar "causes")) (EVar "clashes"))) (DoLet false false (PVar "swaps") (EApp (EVar "swapsIn") (EVar "rows"))) (DoLet false false (PVar "reports") (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteGroup")) (EVar "Map.empty")) (EApp (EApp (EDictApp "flatMap") (EVar "byDiagnosis")) (EApp (EApp (EApp (EVar "grouped") (EVar "decls")) (EVar "rows")) (EVar "swaps"))))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "noteImportedInt") (EVar "importedIntOf")) (EVar "causes"))) (EVar "Map.empty")) (EVar "clashes"))) (DoLet false false (PVar "oneType") (EApp (EApp (EVar "usedAgain") (EVar "performing")) (EVar "decls"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "noteOneType") (EVar "oneType")) (EVar "causes"))) (EVar "imported")) (EVar "clashes"))) (DoLet false false (PVar "helps") (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteSwap")) (EVar "named")) (EVar "swaps"))) (DoExpr (EApp (EApp (EApp (EVar "withReports") (EVar "reports")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "withHelps") (EVar "helps")) (ELit (LInt 0))) (EVar "diags"))))))))
(DTypeSig false "usedAgain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BinderId") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "usedAgain" ((PList) PWild) (EVar "omEmpty"))
(DFunDef false "usedAgain" ((PVar "performing") (PVar "decls")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "n"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (EVar "n")) (EVar "acc")))) (EVar "omEmpty")) (EVar "performing"))) (DoLet false true (PVar "addUse") (ELam ((PVar "acc")) (ELam ((PVar "key")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "key")) (ELit (LInt 1))) (EVar "acc"))))) (DoLet false true (PVar "usesIn") (ELam ((PVar "acc")) (ELam ((PVar "e")) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "names")))) (EApp (EApp (EVar "addUse") (EVar "acc")) (EVar "key"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "usesIn")) (EVar "here")) (EApp (EVar "childExprs") (EVar "e")))))))) (DoLet false false (PVar "uses") (EApp (EApp (EApp (EMethodRef "fold") (EVar "usesIn")) (EVar "Map.empty")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "DeclBody" PWild (PVar "body"))) (EVar "body"))) (EApp (EVar "declBodies") (EVar "d"))))) (EVar "decls")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "b") (PVar "n"))) (EIf (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "Map.get") (EApp (EVar "localBinding") (EVar "b"))) (EVar "uses"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (EVar "n")) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "performing")))))
(DTypeSig false "noteOneType" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Located") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")))))))
(DFunDef false "noteOneType" ((PVar "oneType") (PVar "causes") (PVar "helps") (PVar "c")) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EApp (EVar "omLookup") (EVar "b")) (EVar "oneType"))) (arm PWild () (EVar "None"))))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (EVar "named")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes")))) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EApp (EVar "performingLocalHelp") (EVar "n"))) (EVar "helps"))) (arm (PCon "None") () (EVar "helps"))))))
(DTypeSig true "importedInt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "importedInt" ((PVar "mctx") (PVar "seed") (PVar "n")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "seed") "msImportedValues")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))) (arm (PTuple (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) (PCon "Some" (PVar "mid"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "isBuiltin") (ELit (LString "Int"))) (EVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "stdlibOwnsModule") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")))))) (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))
(DTypeSig false "isBuiltin" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isBuiltin" ((PVar "n") (PVar "t")) (EBinOp "==" (EApp (EVar "shapeKey") (EVar "t")) (EApp (EVar "shapeKey") (EApp (EVar "tconBuiltin") (EVar "n")))))
(DTypeSig false "noteImportedInt" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Located") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")))))))
(DFunDef false "noteImportedInt" ((PVar "importedIntOf") (PVar "causes") (PVar "helps") (PVar "c")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EApp (EVar "stripPrefix") (EVar "globalMark")) (EVar "b"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes"))))) (DoLet false false (PVar "imported") (EApp (EApp (EVar "findMap") (ELam ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (ETuple (EVar "n") (EVar "mid")))) (EApp (EVar "importedIntOf") (EVar "n"))))) (EVar "bound"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "c") "clTypes") (EVar "imported")) (arm (PTuple (PCon "Mismatched" (PVar "a") (PVar "b") PWild) (PCon "Some" (PTuple (PVar "n") (PVar "mid")))) ((GBool (EBinOp "||" (EBinOp "&&" (EApp (EApp (EVar "isBuiltin") (ELit (LString "Int"))) (EVar "a")) (EApp (EApp (EVar "isBuiltin") (ELit (LString "Float"))) (EVar "b"))) (EBinOp "&&" (EApp (EApp (EVar "isBuiltin") (ELit (LString "Float"))) (EVar "a")) (EApp (EApp (EVar "isBuiltin") (ELit (LString "Int"))) (EVar "b")))))) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EApp (EApp (EVar "exportedIntHelp") (EVar "n")) (EVar "mid"))) (EVar "helps"))) (arm PWild () (EVar "helps"))))))
(DTypeSig false "withHelps" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "withHelps" (PWild PWild (PList)) (EListLit))
(DFunDef false "withHelps" ((PVar "helps") (PVar "i") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") PWild PWild (PVar "behind")) (EVar "d")) (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "helps")) (arm (PCon "None") () (EVar "d")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EVar "msg")) (EApp (EVar "Some") (EVar "help"))) (EVar "None")) (EVar "behind"))))) (DoExpr (EBinOp "::" (EVar "here") (EApp (EApp (EApp (EVar "withHelps") (EVar "helps")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig false "clashesOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "Located")))))
(DFunDef false "clashesOf" (PWild (PList)) (EListLit))
(DFunDef false "clashesOf" ((PVar "i") (PCons (PVar "d") (PVar "rest"))) (EMatch (EVar "d") (arm (PCon "TcDiag" PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) PWild PWild PWild (PCon "TcClash" (PVar "types"))) () (EBinOp "::" (ERecordCreate "Located" ((fa "clIndex" (EVar "i")) (fa "clStart" (ETuple (EVar "line") (EVar "col"))) (fa "clTypes" (EVar "types")) (fa "clReport" (EVar "d")))) (EApp (EApp (EVar "clashesOf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "clashesOf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))
(DTypeSig false "byDiagnosis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Located") (TyCon "Nearness"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Located") (TyCon "Nearness"))))))
(DFunDef false "byDiagnosis" ((PVar "members")) (EBlock (DoLet false true (PVar "note") (ELam ((PVar "acc")) (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "helpOf") (EApp (EVar "fst") (EVar "m")))) (EListLit (EVar "m"))) (EVar "acc"))))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (EVar "note")) (EVar "Map.empty")) (EVar "members"))) (DoLet false false (PVar "diagnoses") (EApp (EApp (EMethodRef "filter") (EVar "isSome")) (EApp (EVar "Map.keys") (EVar "groups")))) (DoExpr (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "diagnoses")) (ELit (LInt 1))) (EApp (EVar "Map.values") (EVar "groups")) (EListLit (EVar "members"))))))
(DData Private "Standing" () ((variant "LeftOut" (ConPos)) (variant "StandsFor" (ConPos (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig false "withReports" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "withReports" (PWild PWild (PList)) (EListLit))
(DFunDef false "withReports" ((PVar "reports") (PVar "i") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PVar "later") (EApp (EApp (EApp (EVar "withReports") (EVar "reports")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "reports")) (arm (PCon "None") () (EBinOp "::" (EVar "d") (EVar "later"))) (arm (PCon "Some" (PCon "LeftOut")) () (EVar "later")) (arm (PCon "Some" (PCon "StandsFor" (PVar "others") (PVar "otherHelp"))) () (EBlock (DoLet false false (PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix") PWild) (EVar "d")) (DoLet false true (PVar "lineOf") (ELam ((PVar "r")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Loc" PWild (PVar "line") PWild PWild PWild)) (EVar "line"))) (EApp (EVar "tcLoc") (EVar "r"))))) (DoLet false false (PVar "lines") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "others") (EApp (EMethodRef "filterMap") (EVar "lineOf"))) (EApp (EMethodRef "filter") (ELam ((PVar "l")) (EBinOp "/=" (EApp (EVar "Some") (EVar "l")) (EApp (EVar "lineOf") (EVar "d")))))) (EVar "unique")) (EVar "sort"))) (DoLet false false (PVar "behind") (EIf (EApp (EMethodRef "isEmpty") (EVar "others")) (EVar "TcAlone") (EApp (EApp (EVar "TcAlsoAt") (EApp (EVar "againOnLines") (EVar "lines"))) (EVar "others")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EVar "msg")) (EApp (EApp (EMethodRef "orElse") (EVar "help")) (EVar "otherHelp"))) (EVar "fix")) (EVar "behind")) (EVar "later")))))))))
(DData Private "Nearness" () ((variant "InBinding" (ConPos)) (variant "AtUse" (ConPos)) (variant "AtCall" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Nearness")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InBinding") (PCon "InBinding")) () (EVar "True")) (arm (PTuple (PCon "AtUse") (PCon "AtUse")) () (EVar "True")) (arm (PTuple (PCon "AtCall") (PCon "AtCall")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Nearness")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InBinding") (PCon "InBinding")) () (EVar "Eq")) (arm (PTuple (PCon "InBinding") (PCon "AtUse")) () (EVar "Lt")) (arm (PTuple (PCon "InBinding") (PCon "AtCall")) () (EVar "Lt")) (arm (PTuple (PCon "AtUse") (PCon "InBinding")) () (EVar "Gt")) (arm (PTuple (PCon "AtUse") (PCon "AtUse")) () (EVar "Eq")) (arm (PTuple (PCon "AtUse") (PCon "AtCall")) () (EVar "Lt")) (arm (PTuple (PCon "AtCall") (PCon "InBinding")) () (EVar "Gt")) (arm (PTuple (PCon "AtCall") (PCon "AtUse")) () (EVar "Gt")) (arm (PTuple (PCon "AtCall") (PCon "AtCall")) () (EVar "Eq"))))))
(DTypeSig false "noteGroup" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Located") (TyCon "Nearness"))) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")))))
(DFunDef false "noteGroup" ((PVar "reports") (PVar "members")) (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "c") (PVar "nearness"))) (ETuple (EVar "nearness") (EFieldAccess (EVar "c") "clStart")))) (EVar "members")) (arm (PCons (PTuple (PVar "nearest") PWild) (PAs "rest" (PCons PWild PWild))) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "rest"))) (DoLet false true (PVar "helpThere") (ELam ((PVar "c")) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "clStart") (EFieldAccess (EVar "nearest") "clStart")) (EApp (EVar "helpOf") (EVar "c")) (EVar "None")))) (DoLet false false (PVar "elsewhere") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "others") (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "/=" (EFieldAccess (EVar "c") "clStart") (EFieldAccess (EVar "nearest") "clStart"))))) (EApp (EVar "uniqueOn") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart")))) (EApp (EVar "sortOn") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart")))) (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clReport"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EVar "LeftOut")) (EVar "acc")))) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "nearest") "clIndex")) (EApp (EApp (EVar "StandsFor") (EVar "elsewhere")) (EApp (EApp (EVar "findMap") (EVar "helpThere")) (EVar "others")))) (EVar "reports"))) (EVar "others"))))) (arm PWild () (EVar "reports"))))
(DData Private "Cause" () ((variant "Bound" (ConPos (TyCon "String"))) (variant "Within" (ConPos (TyCon "String"))) (variant "Applied" (ConPos (TyCon "String"))) (variant "Argument" (ConPos (TyCon "String"))) (variant "Result" (ConPos (TyCon "String"))) (variant "Callee" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Cause")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Bound" (PVar "$der$a0")) (PCon "Bound" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Within" (PVar "$der$a0")) (PCon "Within" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Applied" (PVar "$der$a0")) (PCon "Applied" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Argument" (PVar "$der$a0")) (PCon "Argument" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Result" (PVar "$der$a0")) (PCon "Result" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Callee" (PVar "$der$a0")) (PCon "Callee" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "causesAt" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))))))
(DFunDef false "causesAt" ((PVar "decls") (PVar "wanted")) (EBlock (DoLet false false (PVar "sites") (ERecordCreate "Sites" ((fa "siWanted" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "at")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "startKey") (EVar "at"))) (ELit LUnit)) (EVar "acc")))) (EVar "omEmpty")) (EVar "wanted"))) (fa "siCauses" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "siBinders" (EApp (EVar "Ref") (EVar "omEmpty")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EApp (EApp (EDictApp "each") (EApp (EVar "walkBody") (EVar "sites"))) (EApp (EVar "declBodies") (EVar "d"))))) (EVar "decls"))) (DoExpr (EFieldAccess (EFieldAccess (EVar "sites") "siCauses") "value"))))
(DData Private "Sites" () ((variant "Sites" (ConNamed (field "siWanted" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "siCauses" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))))) (field "siBinders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause")))))))) ())
(DTypeSig false "startKey" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "String")))
(DFunDef false "startKey" ((PTuple (PVar "line") (PVar "col"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ""))))
(DTypeSig false "walkBody" (TyFun (TyCon "Sites") (TyFun (TyCon "DeclBody") (TyCon "Unit"))))
(DFunDef false "walkBody" ((PVar "sites") (PCon "DeclBody" (PVar "owner") (PVar "body"))) (EMatch (EVar "owner") (arm (PCon "OwnerClause" (PVar "name") (PVar "ps")) () (EApp (EApp (EApp (EApp (EVar "walkClause") (EVar "sites")) (EApp (EVar "globalBinding") (EVar "name"))) (EVar "ps")) (EVar "body"))) (arm (PCon "OwnerLetGroup" (PVar "name") (PVar "ps")) () (EApp (EApp (EApp (EApp (EVar "walkClause") (EVar "sites")) (EApp (EVar "globalBinding") (EVar "name"))) (EVar "ps")) (EVar "body"))) (arm PWild () (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "body")))))
(DTypeSig false "walkClause" (TyFun (TyCon "Sites") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Unit"))))))
(DFunDef false "walkClause" ((PVar "sites") (PVar "binding") (PVar "ps") (PVar "body")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "bindFrom") (EVar "sites")) (EListLit (EApp (EVar "Within") (EVar "binding"))))) (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit (EApp (EVar "Within") (EVar "binding")))) (EVar "body")))))
(DTypeSig false "bindFrom" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "bindFrom" ((PVar "sites") (PVar "causes") (PVar "p")) (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "b"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sites") "siBinders")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "localBinding") (EVar "b"))) (EVar "causes")) (EUnOp "!" (EFieldAccess (EVar "sites") "siBinders")))))) (EApp (EVar "patBinders") (EVar "p"))))
(DTypeSig false "globalBinding" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "globalBinding" ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "globalMark"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))
(DTypeSig false "globalMark" (TyCon "String"))
(DFunDef false "globalMark" () (ELit (LString "g:")))
(DTypeSig false "namesConstructor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "namesConstructor" ((PVar "binding")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "startsUpper")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "stripPrefix") (EVar "globalMark")) (EVar "binding"))) (EBinOp "<<" (EVar "last") (EApp (EVar "split") (ELit (LString ".")))))))
(DTypeSig true "localBinding" (TyFun (TyCon "BinderId") (TyCon "String")))
(DFunDef false "localBinding" ((PCon "BinderId" (PVar "m") (PVar "i"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))
(DTypeSig false "walk" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walk" ((PVar "sites") (PVar "result") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "note") (EVar "sites")) (EVar "e")) (EBinOp "++" (EVar "result") (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EVar "walkInside") (EVar "sites")) (EVar "result")) (EApp (EVar "stripLocE") (EVar "e"))))))
(DTypeSig false "walkInside" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EDoOrigin" PWild (PVar "inner"))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "inner")))
(DFunDef false "walkInside" ((PVar "sites") PWild (PAs "e" (PCon "EApp" PWild PWild))) (EApp (EApp (EApp (EVar "walkCall") (EVar "sites")) (EApp (EVar "argumentCauses") (EVar "e"))) (EVar "e")))
(DFunDef false "walkInside" ((PVar "sites") PWild (PCon "ELam" (PVar "ps") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "bindFrom") (EVar "sites")) (EListLit))) (EVar "ps"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "body")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "ELet" PWild PWild (PVar "p") (PVar "rhs") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walkBinding") (EVar "sites")) (EVar "p")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "body")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "LetBind" PWild (PVar "clauses") PWild (PVar "b"))) (EApp (EApp (EDictApp "each") (ELam ((PCon "FunClause" (PVar "ps") (PVar "rhs"))) (EApp (EApp (EApp (EApp (EVar "walkClause") (EVar "sites")) (EApp (EVar "localBinding") (EVar "b"))) (EVar "ps")) (EVar "rhs")))) (EVar "clauses")))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "body")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EMatch" (PVar "scrutinee") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "scrutinee"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "Arm" (PVar "p") (PVar "guards") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "sites")) (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "scrutinee"))) (EVar "p"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkGuard") (EVar "sites"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "body")))))) (EVar "arms")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "f")))))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EDictApp "each") (ELam ((PCon "GuardArm" (PVar "guards") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "walkGuard") (EVar "sites"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "body")))))) (EVar "arms")))
(DFunDef false "walkInside" ((PVar "sites") (PVar "result") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "walkStmts") (EVar "sites")) (EVar "result")) (EVar "stmts")))
(DFunDef false "walkInside" ((PVar "sites") PWild (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EVar "walkStmts") (EVar "sites")) (EListLit)) (EVar "stmts")))
(DFunDef false "walkInside" ((PVar "sites") PWild (PVar "e")) (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit))) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "walkCall" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walkCall" ((PVar "sites") (PVar "callee") (PVar "call")) (ELetGroup ((lgb "go" (clause ((PCon "EApp" (PVar "f") (PVar "x"))) (EBlock (DoExpr (EApp (EVar "go") (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "callee")) (EVar "x"))))) (clause ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "go") (EVar "inner"))) (clause ((PVar "e")) (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "e"))))))) (EApp (EVar "go") (EVar "call"))))
(DTypeSig false "walkGuard" (TyFun (TyCon "Sites") (TyFun (TyCon "Guard") (TyCon "Unit"))))
(DFunDef false "walkGuard" ((PVar "sites") (PCon "GBool" (PVar "c"))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "c")))
(DFunDef false "walkGuard" ((PVar "sites") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EApp (EVar "walkBinding") (EVar "sites")) (EVar "p")) (EVar "e")))
(DTypeSig false "walkBinding" (TyFun (TyCon "Sites") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Unit")))))
(DFunDef false "walkBinding" ((PVar "sites") (PVar "p") (PVar "rhs")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "sites")) (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "rhs"))) (EVar "p")))))
(DTypeSig false "walkStmts" (TyFun (TyCon "Sites") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Unit")))))
(DFunDef false "walkStmts" ((PVar "sites") (PVar "result") (PVar "stmts")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EVar "result")) (EVar "e"))) (clause ((PCons (PVar "stmt") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "walkStmt") (EVar "sites")) (EVar "stmt"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "stmts"))))
(DTypeSig false "walkStmt" (TyFun (TyCon "Sites") (TyFun (TyCon "DoStmt") (TyCon "Unit"))))
(DFunDef false "walkStmt" ((PVar "sites") (PCon "DoExpr" (PVar "e"))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "e")))
(DFunDef false "walkStmt" ((PVar "sites") (PCon "DoBind" (PVar "p") (PVar "e"))) (EApp (EApp (EApp (EVar "walkBinding") (EVar "sites")) (EVar "p")) (EVar "e")))
(DFunDef false "walkStmt" ((PVar "sites") (PCon "DoLet" PWild PWild (PVar "p") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "walkBinding") (EVar "sites")) (EVar "p")) (EVar "e")))
(DFunDef false "walkStmt" ((PVar "sites") (PCon "DoAssign" PWild (PVar "e"))) (EApp (EApp (EApp (EVar "walk") (EVar "sites")) (EListLit)) (EVar "e")))
(DTypeSig false "note" (TyFun (TyCon "Sites") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Cause")) (TyCon "Unit")))))
(DFunDef false "note" ((PVar "sites") (PVar "e") (PVar "causes")) (EMatch (EApp (EVar "firstExprLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "causes"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "startKey") (ETuple (EVar "line") (EVar "col")))) (EFieldAccess (EVar "sites") "siWanted"))))) (EBlock (DoLet false false (PVar "key") (EApp (EVar "startKey") (ETuple (EVar "line") (EVar "col")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sites") "siCauses")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "++" (EVar "causes") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "sites") "siCauses")))))) (EUnOp "!" (EFieldAccess (EVar "sites") "siCauses"))))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "valueCauses" (TyFun (TyCon "Sites") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Cause")))))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "ELoc" PWild (PVar "inner"))) (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "inner")))
(DFunDef false "valueCauses" (PWild (PAs "e" (PCon "EApp" PWild PWild))) (EBinOp "++" (EApp (EVar "headCauses") (EVar "e")) (EApp (EApp (EMethodRef "map") (EVar "Result")) (EApp (EVar "callsOf") (EVar "e")))))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "a")) (EApp (EApp (EVar "valueCauses") (EVar "sites")) (EVar "b"))))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "valueCauses") (EVar "sites"))) (EVar "es")))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "valueCauses") (EVar "sites"))) (EVar "es")))
(DFunDef false "valueCauses" ((PVar "sites") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "valueCauses") (EVar "sites"))) (EVar "es")))
(DFunDef false "valueCauses" ((PVar "sites") (PVar "e")) (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" (PVar "binding")) ((GBool (EApp (EVar "namesConstructor") (EVar "binding")))) (EListLit)) (arm (PCon "Some" (PVar "binding")) () (EBinOp "::" (EApp (EVar "Bound") (EVar "binding")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "binding")) (EUnOp "!" (EFieldAccess (EVar "sites") "siBinders")))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "argumentCauses" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Cause"))))
(DFunDef false "argumentCauses" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EApp (EVar "headCauses") (EVar "e")) (EApp (EApp (EMethodRef "map") (EVar "Callee")) (EApp (EMethodRef "toList") (EApp (EVar "occurrenceName") (EApp (EVar "stripLocE") (EApp (EVar "fst") (EApp (EVar "appSpineExpr") (EVar "e")))))))) (EApp (EApp (EMethodRef "map") (EVar "Argument")) (EApp (EVar "callsOf") (EVar "e")))))
(DTypeSig false "callsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "callsOf" ((PVar "e")) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EVar "callKey")) (EApp (EVar "firstExprLoc") (EVar "e")))))
(DTypeSig false "callKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "callKey" ((PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (EApp (EVar "startKey") (ETuple (EVar "line") (EVar "col"))))
(DTypeSig false "headCauses" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Cause"))))
(DFunDef false "headCauses" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "headCauses") (EVar "f")))
(DFunDef false "headCauses" ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "headCauses") (EVar "inner")))
(DFunDef false "headCauses" ((PVar "e")) (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" (PVar "binding")) () (EListLit (EApp (EVar "Applied") (EVar "binding")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "occurrence" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "occurrence" ((PCon "ERef" (PVar "n") (PVar "ref"))) (EApp (EVar "Some") (EApp (EApp (EVar "bindingOf") (EVar "n")) (EVar "ref"))))
(DFunDef false "occurrence" ((PCon "EDictAt" (PVar "n") (PVar "ref") PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "bindingOf") (EVar "n")) (EVar "ref"))))
(DFunDef false "occurrence" ((PCon "EVar" (PVar "n"))) (EApp (EVar "Some") (EApp (EVar "globalBinding") (EVar "n"))))
(DFunDef false "occurrence" (PWild) (EVar "None"))
(DTypeSig false "bindingOf" (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "String"))))
(DFunDef false "bindingOf" (PWild (PCon "Local" (PVar "b"))) (EApp (EVar "localBinding") (EVar "b")))
(DFunDef false "bindingOf" ((PVar "n") (PCon "Global" PWild)) (EApp (EVar "globalBinding") (EVar "n")))
(DData Private "Placed" () ((variant "Placed" (ConPos (TyCon "Located") (TyApp (TyCon "List") (TyCon "Cause")) (TyCon "String")))) ())
(DTypeSig false "placed" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyCon "List") (TyCon "Located")) (TyApp (TyCon "List") (TyCon "Placed")))))
(DFunDef false "placed" ((PVar "causes") (PVar "clashes")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EBinOp "<<" (EVar "pairKey") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clTypes")))) (EVar "clashes"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "Placed") (EVar "c")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes")))) (EApp (EApp (EVar "typesKey") (EVar "pairs")) (EFieldAccess (EVar "c") "clTypes"))))) (EVar "clashes")))))
(DTypeSig false "grouped" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyFun (TyApp (TyCon "List") (TyCon "Swap")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Located") (TyCon "Nearness"))))))))
(DFunDef false "grouped" ((PVar "decls") (PVar "rows") (PVar "swaps")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "declaredTypes") (EVar "decls"))) (DoLet false false (PVar "faulty") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "withinKeys")) (EVar "rows"))) (EVar "omEmpty"))) (DoLet false false (PVar "misplaced") (EApp (EApp (EApp (EMethodRef "fold") (EVar "swapKeys")) (EApp (EVar "misplacedKeys") (EVar "rows"))) (EVar "swaps"))) (DoLet false false (PVar "keyed") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rowKeys") (EVar "own")) (EVar "faulty")) (EVar "misplaced"))) (EVar "rows"))) (DoLet false false (PVar "called") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "appliedKeys")) (EVar "rows"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "joinedByKey") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "row") (PVar "keys")) (ETuple (EApp (EApp (EVar "nearness") (EVar "called")) (EVar "row")) (EVar "keys")))) (EVar "rows")) (EVar "keyed"))))))
(DTypeSig false "rowKeys" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rowKeys" ((PVar "own") (PVar "faulty") (PVar "misplaced") (PVar "row")) (EBlock (DoLet false false (PCon "Placed" (PVar "c") (PVar "causes") (PVar "types")) (EVar "row")) (DoLet false false (PVar "missing") (EMatch (EFieldAccess (EVar "c") "clTypes") (arm (PCon "MissingImpl" PWild (PCons (PVar "t") PWild)) ((GBool (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "own")))) (EApp (EVar "headTyconNameMono") (EVar "t"))))) (EListLit (EVar "types"))) (arm (PCon "AmbiguousGoal" PWild PWild) () (EListLit (EVar "types"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " is "))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))))) (arm PWild () (EVar "None"))))) (EVar "causes"))) (DoLet false false (PVar "applied") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "faulty")))) (EApp (EVar "appliedKeys") (EVar "row")))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EFieldAccess (EVar "c") "clIndex")) (EVar "misplaced")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "missing") (EVar "bound")) (EApp (EVar "withinKeys") (EVar "row"))) (EVar "applied")) (EVar "moved")))))
(DTypeSig false "nearness" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Placed") (TyTuple (TyCon "Located") (TyCon "Nearness")))))
(DFunDef false "nearness" ((PVar "called") (PVar "row")) (EBlock (DoLet false false (PCon "Placed" (PVar "c") (PVar "causes") PWild) (EVar "row")) (DoLet false false (PVar "isCall") (EApp (EApp (EVar "anyList") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Result" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "causes"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "called")))) (EApp (EVar "withinKeys") (EVar "row"))) (ETuple (EVar "c") (EVar "InBinding")) (EIf (EVar "isCall") (ETuple (EVar "c") (EVar "AtCall")) (ETuple (EVar "c") (EVar "AtUse")))))))
(DData Private "Side" () ((variant "Side" (ConNamed (field "sdError" (TyCon "Int")) (field "sdStart" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "sdCallee" (TyApp (TyCon "Option") (TyCon "String"))) (field "sdCall" (TyCon "String")) (field "sdWanted" (TyCon "Mono")) (field "sdGiven" (TyApp (TyCon "Option") (TyCon "Mono")))))) ())
(DTypeSig false "argumentSides" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "Side"))))
(DFunDef false "argumentSides" ((PCon "Placed" (PVar "c") (PVar "causes") PWild)) (EMatch (EFieldAccess (EVar "c") "clTypes") (arm (PCon "Mismatched" (PVar "a") (PVar "b") (PVar "place")) () (EBlock (DoLet false false (PTuple (PVar "wanted") (PVar "given")) (EApp (EApp (EApp (EVar "option") (ETuple (EVar "a") (EVar "b"))) (ELam ((PVar "p")) (ETuple (EFieldAccess (EVar "p") "apWanted") (EFieldAccess (EVar "p") "apGiven")))) (EVar "place"))) (DoLet false true (PVar "sideOf") (ELam ((PVar "call")) (ELam ((PVar "t")) (ELam ((PVar "known")) (ERecordCreate "Side" ((fa "sdError" (EFieldAccess (EVar "c") "clIndex")) (fa "sdStart" (EFieldAccess (EVar "c") "clStart")) (fa "sdCallee" (EApp (EApp (EVar "findMap") (EVar "calleeOf")) (EVar "causes"))) (fa "sdCall" (EVar "call")) (fa "sdWanted" (EVar "t")) (fa "sdGiven" (EVar "known")))))))) (DoLet false false (PVar "ownCall") (EApp (EApp (EMethodRef "andThen") (EVar "place")) (ELam ((PVar "p")) (EApp (EApp (EMethodRef "map") (EVar "callKey")) (EFieldAccess (EVar "p") "apCall"))))) (DoLet false true (PVar "argumentOf") (ELam ((PVar "call")) (EMatch (EVar "ownCall") (arm (PCon "Some" (PVar "own")) ((GBool (EBinOp "/=" (EVar "own") (EVar "call")))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "sideOf") (EVar "call")) (EVar "wanted")) (EApp (EVar "Some") (EVar "given")))))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (ETuple (EVar "cause") (EApp (EVar "normalize") (EVar "given"))) (arm (PTuple (PCon "Argument" (PVar "call")) PWild) () (EApp (EVar "argumentOf") (EVar "call"))) (arm (PTuple (PCon "Result" (PVar "call")) (PCon "TFun" (PVar "t") PWild PWild)) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "sideOf") (EVar "call")) (EVar "t")) (EVar "None")))) (arm PWild () (EVar "None"))))) (EVar "causes"))))) (arm PWild () (EListLit))))
(DData Private "Swap" () ((variant "Swap" (ConNamed (field "swFirst" (TyCon "Side")) (field "swSecond" (TyCon "Side"))))) ())
(DTypeSig false "calleeOf" (TyFun (TyCon "Cause") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "calleeOf" ((PCon "Callee" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "calleeOf" (PWild) (EVar "None"))
(DTypeSig false "swapsIn" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyCon "Swap"))))
(DFunDef false "swapsIn" ((PVar "rows")) (EApp (EApp (EDictApp "flatMap") (EVar "swapOf")) (EApp (EVar "byCall") (EVar "rows"))))
(DTypeSig false "swapOf" (TyFun (TyApp (TyCon "List") (TyCon "Side")) (TyApp (TyCon "List") (TyCon "Swap"))))
(DFunDef false "swapOf" ((PVar "sides")) (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "sdStart"))) (EVar "sides")) (arm (PList (PVar "a") (PVar "b")) () (EMatch (ETuple (EFieldAccess (EVar "a") "sdGiven") (EFieldAccess (EVar "b") "sdGiven")) (arm (PTuple (PCon "Some" (PVar "x")) (PCon "Some" (PVar "y"))) () (EBlock (DoLet false false (PVar "reversed") (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EApp (EVar "isFunction") (EFieldAccess (EVar "a") "sdWanted")) (EApp (EVar "isFunction") (EFieldAccess (EVar "b") "sdWanted"))) (EBinOp "==" (EApp (EVar "isFunction") (EVar "x")) (EApp (EVar "isFunction") (EFieldAccess (EVar "b") "sdWanted")))) (EBinOp "==" (EApp (EVar "isFunction") (EVar "y")) (EApp (EVar "isFunction") (EFieldAccess (EVar "a") "sdWanted"))))) (DoLet false false (PTuple (PVar "wanted") (PVar "value")) (EIf (EApp (EVar "isFunction") (EVar "x")) (ETuple (EFieldAccess (EVar "a") "sdWanted") (EVar "y")) (ETuple (EFieldAccess (EVar "b") "sdWanted") (EVar "x")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EVar "reversed") (EApp (EVar "isSome") (EApp (EVar "headTyconNameMono") (EVar "value")))) (EApp (EVar "not") (EApp (EApp (EVar "typesClash") (EVar "wanted")) (EVar "value")))) (EListLit (ERecordCreate "Swap" ((fa "swFirst" (EVar "a")) (fa "swSecond" (EVar "b"))))) (EListLit))))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))
(DTypeSig false "isFunction" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isFunction" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "swapKeys" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Swap") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "swapKeys" ((PVar "keys") (PRec "Swap" ((rf "swFirst" None) (rf "swSecond" None)) false)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "s") "sdError")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "sdCall"))) (ELit (LString " swapped"))))) (EVar "acc")))) (EVar "keys")) (EListLit (EVar "swFirst") (EVar "swSecond"))))
(DTypeSig false "noteSwap" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Swap") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "noteSwap" ((PVar "helps") (PRec "Swap" ((rf "swFirst" None) (rf "swSecond" None)) false)) (EBlock (DoLet false false (PVar "help") (EApp (EApp (EVar "swappedArgumentsHelp") (EFieldAccess (EVar "swFirst") "sdCallee")) (EApp (EVar "isFunction") (EFieldAccess (EVar "swFirst") "sdWanted")))) (DoExpr (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "swFirst") "sdError")) (EVar "help")) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "swSecond") "sdError")) (EVar "help")) (EVar "helps"))))))
(DTypeSig false "byCall" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Side")))))
(DFunDef false "byCall" ((PVar "rows")) (EApp (EVar "Map.values") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "s") "sdCall")) (EListLit (EVar "s"))) (EVar "acc")))) (EVar "Map.empty")) (EApp (EApp (EDictApp "flatMap") (EVar "argumentSides")) (EVar "rows")))))
(DTypeSig false "misplacedKeys" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "misplacedKeys" ((PVar "rows")) (EBlock (DoLet false true (PVar "keysOf") (ELam ((PRec "SideKeys" ((rf "side" None) (rf "wanted" None) (rf "given" None)) false)) (ETuple (EFieldAccess (EVar "side") "sdError") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "side") "sdCall"))) (ELit (LString " places "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))) (EBinOp "::" (EVar "wanted") (EApp (EMethodRef "toList") (EVar "given"))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "keys"))) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "i")) (EVar "keys")) (EVar "acc")))) (EVar "Map.empty")) (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EBinOp "<<" (EApp (EMethodRef "map") (EVar "keysOf")) (EVar "outOfPlace")) (EVar "sideKeys"))) (EApp (EVar "byCall") (EVar "rows")))))))
(DData Private "SideKeys" () ((variant "SideKeys" (ConNamed (field "side" (TyCon "Side")) (field "wanted" (TyCon "String")) (field "given" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "sideKeys" (TyFun (TyApp (TyCon "List") (TyCon "Side")) (TyApp (TyCon "List") (TyCon "SideKeys"))))
(DFunDef false "sideKeys" ((PVar "sides")) (EBlock (DoLet false true (PVar "alike") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "Some") (EApp (EVar "shapeKey") (EFieldAccess (EVar "s") "sdWanted"))) (EApp (EApp (EMethodRef "map") (EVar "shapeKey")) (EFieldAccess (EVar "s") "sdGiven"))))) (DoLet false false (PVar "keyOf") (EIf (EApp (EApp (EDictApp "any") (EVar "alike")) (EVar "sides")) (EVar "wholeKey") (EVar "shapeKey"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "SideKeys") (EVar "s")) (EApp (EVar "keyOf") (EFieldAccess (EVar "s") "sdWanted"))) (EApp (EApp (EMethodRef "map") (EVar "keyOf")) (EFieldAccess (EVar "s") "sdGiven"))))) (EVar "sides")))))
(DTypeSig false "outOfPlace" (TyFun (TyApp (TyCon "List") (TyCon "SideKeys")) (TyApp (TyCon "List") (TyCon "SideKeys"))))
(DFunDef false "outOfPlace" ((PVar "sides")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "Set.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "wanted"))) (EVar "sides")))) (DoLet false false (PVar "given") (EApp (EVar "Set.fromList") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "given"))) (EVar "sides")))) (DoLet false false (PVar "isShort") (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EApp (EVar "isNone") (EFieldAccess (EVar "s") "given")))) (EVar "sides"))) (DoLet false true (PVar "fits") (ELam ((PVar "s")) (EMatch (EFieldAccess (EAnnot (EVar "s") (TyCon "SideKeys")) "given") (arm (PCon "None") () (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "s") "wanted")) (EVar "given"))) (arm (PCon "Some" (PVar "t")) () (EBinOp "&&" (EApp (EApp (EVar "Set.has") (EVar "t")) (EVar "wanted")) (EBinOp "||" (EVar "isShort") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "s") "wanted")) (EVar "given")))))))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (EVar "fits")) (EVar "sides"))) (DoExpr (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "kept")) (EApp (EMethodRef "length") (EVar "sides"))) (EVar "sides") (EApp (EVar "outOfPlace") (EVar "kept"))))))
(DTypeSig false "withinKeys" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "withinKeys" ((PCon "Placed" PWild (PVar "causes") (PVar "types"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Within" (PVar "b")) () (EApp (EVar "Some") (EApp (EApp (EVar "withinKey") (EVar "types")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EVar "causes")))
(DTypeSig false "appliedKeys" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "appliedKeys" ((PCon "Placed" PWild (PVar "causes") (PVar "types"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Applied" (PVar "b")) () (EApp (EVar "Some") (EApp (EApp (EVar "withinKey") (EVar "types")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EVar "causes")))
(DTypeSig false "withinKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withinKey" ((PVar "types") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " has "))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))))
(DTypeSig false "typesKey" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Clash") (TyCon "String"))))
(DFunDef false "typesKey" (PWild (PCon "Mismatched" (PVar "a") (PVar "b") PWild)) (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b")))
(DFunDef false "typesKey" (PWild (PCon "AmbiguousGoal" (PVar "iface") (PVar "args"))) (EBinOp "++" (EBinOp "++" (ELit (LString "several ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "goalKey") (EVar "iface")) (EVar "args")))) (ELit (LString ""))))
(DFunDef false "typesKey" ((PVar "pairs") (PCon "MissingImpl" (PVar "iface") (PVar "args"))) (EMatch (EVar "args") (arm (PList (PVar "t")) ((GBool (EBinOp "==" (EVar "iface") (ELit (LString "Num"))))) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "pairs")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "mismatchKey") (EVar "t")) (EApp (EVar "tconBuiltin") (EVar "n"))))) (EListLit (ELit (LString "Int")) (ELit (LString "Float"))))) (arm (PList (PVar "only")) () (EVar "only")) (arm PWild () (EApp (EApp (EVar "goalKey") (EVar "iface")) (EVar "args"))))) (arm PWild () (EApp (EApp (EVar "goalKey") (EVar "iface")) (EVar "args")))))
(DTypeSig false "goalKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "String"))))
(DFunDef false "goalKey" ((PVar "iface") (PVar "args")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "shapeKey")) (EVar "args"))))) (ELit (LString ""))))
(DTypeSig false "pairKey" (TyFun (TyCon "Clash") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pairKey" ((PCon "Mismatched" (PVar "a") (PVar "b") PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b"))))
(DFunDef false "pairKey" ((PCon "MissingImpl" PWild PWild)) (EVar "None"))
(DFunDef false "pairKey" ((PCon "AmbiguousGoal" PWild PWild)) (EVar "None"))
(DTypeSig false "mismatchKey" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "String"))))
(DFunDef false "mismatchKey" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "ka") (PVar "kb")) (ETuple (EApp (EVar "shapeKey") (EVar "a")) (EApp (EVar "shapeKey") (EVar "b")))) (DoExpr (EIf (EBinOp "<" (EVar "ka") (EVar "kb")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ka"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "kb"))) (ELit (LString ""))) (EIf (EBinOp "<" (EVar "kb") (EVar "ka")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kb"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "ka"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "wholeKey") (EVar "a")))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EApp (EVar "wholeKey") (EVar "b")))) (ELit (LString ""))))))))
(DTypeSig false "wholeKey" (TyFun (TyCon "Mono") (TyCon "String")))
(DFunDef false "wholeKey" ((PVar "t")) (EApp (EApp (EApp (EVar "oblArgKeyNaming") (EApp (EVar "numberIn") (EVar "t"))) (EVar "intToString")) (EVar "t")))
(DTypeSig false "shapeKey" (TyFun (TyCon "Mono") (TyCon "String")))
(DFunDef false "shapeKey" ((PVar "t")) (ELetGroup ((lgb "number" (clause () (EApp (EVar "numberIn") (EVar "t")))) (lgb "go" (clause ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "++" (EBinOp "++" (ELit (LString "v")) (EApp (EVar "$core.display") (EApp (EVar "number") (EApp (EVar "tyvarId") (EVar "cell"))))) (ELit (LString ".")))) (arm (PCon "TCon" (PVar "n") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "n")))) (ELit (LString "")))) (arm (PCon "TRigid" (PVar "n")) () (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "n")))) (ELit (LString "")))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "a")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "b")))) (ELit (LString "")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "f")) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "a")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "b")))) (ELit (LString "")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "go") (EVar "a"))) (arm (PCon "TEff" PWild) () (ELit (LString "e"))) (arm (PCon "TAuth" PWild) () (ELit (LString "i"))))))) (EApp (EVar "go") (EVar "t"))))
(DTypeSig false "numberIn" (TyFun (TyCon "Mono") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "numberIn" ((PVar "t")) (EBlock (DoLet false false (PVar "numbers") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam (PWild (PVar "old")) (EVar "old"))) (EVar "id")) (EApp (EVar "Map.size") (EVar "acc"))) (EVar "acc")))) (EVar "Map.empty")) (EApp (EVar "monoUnboundIds") (EVar "t")))) (DoExpr (ELam ((PVar "id")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "intToString")) (EApp (EApp (EVar "Map.get") (EVar "id")) (EVar "numbers")))))))
(DTypeSig false "declaredTypes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "declaredTypes" ((PVar "decls")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "declaredType")) (EVar "decls"))) (EVar "omEmpty")))
(DTypeSig false "declaredType" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declaredType" ((PRec "DData" ((rf "dataName" None)) true)) (EApp (EVar "Some") (EVar "dataName")))
(DFunDef false "declaredType" ((PRec "DNewtype" ((rf "newtypeName" None)) true)) (EApp (EVar "Some") (EVar "newtypeName")))
(DFunDef false "declaredType" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaredType") (EVar "d")))
(DFunDef false "declaredType" (PWild) (EVar "None"))
(DTypeSig false "joinedByKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "joinedByKey" ((PVar "rows")) (EBlock (DoLet false false (PTuple PWild (PVar "groups")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "addRow")) (ETuple (EVar "omEmpty") (EVar "Map.empty"))) (EApp (EVar "indexed") (EVar "rows")))) (DoExpr (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "reverseL") (EVar "fst"))) (EApp (EVar "Map.values") (EVar "groups"))))))
(DTypeSig false "addRow" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyTuple (TyCon "Int") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "String")))) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "addRow" ((PTuple (PVar "groupOf") (PVar "groups")) (PTuple (PVar "i") (PTuple (PVar "row") (PVar "keys")))) (EMatch (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "groupOf")))) (EVar "keys"))) (arm (PList) () (ETuple (EApp (EApp (EApp (EVar "pointed") (EVar "i")) (EVar "keys")) (EVar "groupOf")) (EApp (EApp (EApp (EVar "Map.insert") (EVar "i")) (ETuple (EListLit (EVar "row")) (EVar "keys"))) (EVar "groups")))) (arm (PCons (PVar "into") (PVar "others")) () (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EListLit))) (EApp (EApp (EVar "Map.get") (EVar "into")) (EVar "groups")))) (DoLet false false (PVar "absorbed") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "g")) (EApp (EApp (EVar "Map.get") (EVar "g")) (EVar "groups")))) (EVar "others"))) (DoLet false false (PVar "moved") (EBinOp "++" (EVar "keys") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "absorbed")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "pointed") (EVar "into")) (EVar "moved")) (EVar "groupOf")) (EBinOp "|>" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "g")) (EApp (EApp (EVar "Map.delete") (EVar "g")) (EVar "acc")))) (EVar "groups")) (EVar "others")) (EApp (EApp (EVar "Map.insert") (EVar "into")) (ETuple (EBinOp "::" (EVar "row") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "fst")) (EVar "absorbed")) (EApp (EVar "fst") (EVar "joined")))) (EBinOp "++" (EVar "moved") (EApp (EVar "snd") (EVar "joined"))))))))))))
(DTypeSig false "pointed" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "pointed" ((PVar "group") (PVar "keys") (PVar "groupOf")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "k")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "group")) (EVar "acc")))) (EVar "groupOf")) (EVar "keys")))
