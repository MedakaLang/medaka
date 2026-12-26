# META
source_lines=587
stages=DESUGAR,MARK
# SOURCE
-- tc_error_causes: what the type errors of a module come from.
--
-- One mistake is one report.  A binding of the wrong type clashes at each of its uses, and
-- a wrong signature at each part of the body it types and at each call.  Such errors name
-- the same types and share the binding they come from; the report kept is the one nearest
-- to it, and its text names the lines of the others.  A report stands for every group, so
-- no program is accepted for it, and with the mistake put right an error of another cause
-- is reported at its own place.

import frontend.ast.{
  Arm(..), BinderId(..), Decl(..), DoStmt(..), Expr(..), FunClause(..),
  Guard(..), GuardArm(..), LetBind(..), Loc(..), NameRef(..), Pat, patBinders,
  stripLocE
}
import frontend.ast_walk.{
  BodyOwner(..), childExprs, declBodies, DeclBody(..), firstExprLoc
}
import frontend.resolve.{againOnLines}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omLookup}
import support.util.{anyList, contains, reverseL}
import types.publish.{TcDiag(..)}
import types.repr.{Scheme(..), ppMono}
import types.tc_diag.{stdlibOwnsModule}
import types.tc_diag_text.{
  Clashing(..), argumentTypes, clashingTypes, exportedIntHelp
}
import types.tc_types.{ModuleCtx, ModuleSeed}
import list.{findMap, head, indexed, sort, sortOn, unique, zipWith}
import map as Map
import set as Set
import string.{splitOnce, stripPrefix, words}

-- An error that a binding of the wrong type can repeat: its place in the list, the start
-- of its span, the types it names, and those of the whole argument where they are parts.
data Clash = Clash {
  clIndex : Int,
  clStart : (Int, Int),
  clTypes : Clashing,
  clArgument : Option (String, String),
  clHelp : Option String,
}

-- The errors [diags] of the module [decls] as they are reported.  [importedIntOf] is the
-- module an imported name comes from, for a name that is an `Int` there.
export
reportsByCause : (String -> Option String) ->
  List Decl ->
  List TcDiag ->
  List TcDiag
reportsByCause importedIntOf decls diags = match clashesOf 0 diags
  [] => diags
  clashes =>
    let causes = causesAt decls (map (c => c.clStart) clashes)
    let reports =
      fold
        noteGroup
        Map.empty
        (flatMap byDiagnosis (grouped decls causes clashes))
    let helps = fold (noteImportedInt importedIntOf causes) Map.empty clashes
    withReports reports 0 (withHelps helps 0 diags)

-- The module that exports the imported name [n], where that is a module of the program and
-- the name is an `Int` there.
export
importedInt : ModuleCtx -> ModuleSeed -> String -> Option String
importedInt mctx seed n = match (
  omLookup n seed.msImportedValues,
  omLookup n mctx.mcCells.currentImportDefinersRef.value,
)
  (Some (Forall _ _ _ _ _ t), Some mid) if ppMono t == "Int"
    && not (stdlibOwnsModule mctx.mcGraph mid) => Some mid
  _ => None

-- A whole number exported with no signature is an `Int`, whatever its importers want of it.
noteImportedInt : (String -> Option String) ->
  OrdMap (List Cause) ->
  Map.Map Int String ->
  Clash ->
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
    (Mismatched a b, Some (n, mid)) if mismatchKey a b
      == mismatchKey "Int" "Float" =>
      Map.insert c.clIndex (exportedIntHelp n mid) helps
    _ => helps

withHelps : Map.Map Int String -> Int -> List TcDiag -> List TcDiag
withHelps _ _ [] = []
withHelps helps i (d :: rest) =
  let (TcDiag code sev loc msg _ _) = d
  let here = match Map.get i helps
    None => d
    Some help => TcDiag code sev loc msg (Some help) None
  here :: withHelps helps (i + 1) rest

clashesOf : Int -> List TcDiag -> List Clash
clashesOf _ [] = []
clashesOf i ((TcDiag code _ (Some (Loc _ line col _ _)) msg help _) :: rest)
  | (Some types) <- clashingTypes code msg =
    Clash {
        clIndex = i,
        clStart = (line, col),
        clTypes = types,
        clArgument = argumentTypes msg,
        clHelp = help,
      }
      :: clashesOf (i + 1) rest
clashesOf i (_ :: rest) = clashesOf (i + 1) rest

-- Errors with different helps are of different mistakes: two calls that take one argument
-- can each be of a function that the wrong module supplies.
byDiagnosis : List (Clash, Nearness) -> List (List (Clash, Nearness))
byDiagnosis members =
  let note acc m = Map.insertWith (++) (fst m).clHelp [m] acc
  let groups = fold note Map.empty members
  let diagnoses = filter isSome (Map.keys groups)
  if length diagnoses > 1 then Map.values groups else [members]

-- What becomes of an error of a group: another one stands for it, or it stands for the
-- others, on these lines, with this help where it has none of its own.
data Standing = LeftOut | StandsFor (List Int) (Option String)

-- [diags] with each error as [reports] has it.
withReports : Map.Map Int Standing -> Int -> List TcDiag -> List TcDiag
withReports _ _ [] = []
withReports reports i (d :: rest) =
  let later = withReports reports (i + 1) rest
  match Map.get i reports
    None => d :: later
    Some LeftOut => later
    Some (StandsFor lines otherHelp) =>
      let (TcDiag code sev loc msg help fix) = d
      let text = msg ++ againOnLines lines
      TcDiag code sev loc text (orElse help otherHelp) fix :: later

-- Where an error stands to the mistake behind it, the nearest place first: in the body of
-- the binding at fault, at a use of it, at a call as a whole.
data Nearness = InBinding | AtUse | AtCall deriving (Eq, Ord)

-- A group's report is its error nearest the mistake, the first in the source of those: of
-- a branch and the `if` it belongs to, the `if`, whose wanted type a signature gives.
noteGroup : Map.Map Int Standing ->
  List (Clash, Nearness) ->
  Map.Map Int Standing
noteGroup reports members =
  match sortOn ((c, nearness) => (nearness, c.clStart)) members
    (nearest, _) :: rest@(_ :: _) =>
      let others = map fst rest
      let lineOf = fst << (c => c.clStart)
      let lines =
        others |> map lineOf |> filter (/= lineOf nearest) |> unique |> sort
      let helpThere c = if c.clStart == nearest.clStart then c.clHelp else None
      fold
        (acc c => Map.insert c.clIndex LeftOut acc)
        (Map.insert
          nearest.clIndex
          (StandsFor lines (findMap helpThere others))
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
data Cause =
  | Bound String
  | Within String
  | Applied String
  | Argument String
  | Result String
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
valueCauses sites e = match occurrence e
  Some binding =>
    Bound binding :: optionOr [] (omLookup binding !sites.siBinders)
  None => []

argumentCauses : Expr -> List Cause
argumentCauses e = headCauses e ++ map Argument (callsOf e)

-- A call, by where it starts.
callsOf : Expr -> List String
callsOf e = match firstExprLoc e
  Some (Loc _ line col _ _) => [startKey (line, col)]
  None => []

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
data Placed = Placed Clash (List Cause) String

-- [clashes] by the mistake behind them.
grouped : List Decl ->
  OrdMap (List Cause) ->
  List Clash ->
  List (List (Clash, Nearness))
grouped decls causes clashes =
  let own = declaredTypes decls
  let pairs = unique (filterMap (pairKey << (c => c.clTypes)) clashes)
  let rows =
    map
      (c =>
        Placed
          c
          (optionOr [] (omLookup (startKey c.clStart) causes))
          (typesKey pairs c.clTypes))
      clashes
  let faulty =
    fold (acc k => omInsert k () acc) omEmpty (flatMap withinKeys rows)
  let misplaced = misplacedKeys rows
  let keyed = map (rowKeys own faulty misplaced) rows
  let called =
    fold (acc k => omInsert k () acc) omEmpty (flatMap appliedKeys rows)
  joinedByKey (zipWith (row keys => (nearness called row, keys)) rows keyed)

rowKeys : OrdMap Unit ->
  OrdMap Unit ->
  Map.Map Int (List String) ->
  Placed ->
  List String
rowKeys own faulty misplaced row =
  let (Placed c causes types) = row
  let missing = match c.clTypes
    MissingImpl _ t if omHasKey (headWord t) own => [types]
    AmbiguousGoal _ => [types]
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
nearness : OrdMap Unit -> Placed -> (Clash, Nearness)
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
  sdCall : String,
  sdWanted : String,
  sdGiven : Option String,
}

argumentSides : Placed -> List Side
argumentSides (Placed c causes _) = match c.clTypes
  Mismatched a b =>
    let (wanted, given) = optionOr (a, b) c.clArgument
    filterMap
      (cause => match cause
        Argument call => Some Side {
          sdError = c.clIndex,
          sdCall = call,
          sdWanted = wanted,
          sdGiven = Some given,
        }
        Result call =>
          map
            ((t, _) => Side {
              sdError = c.clIndex,
              sdCall = call,
              sdWanted = t,
              sdGiven = None,
            })
            (splitOnce " -> " given)
        _ => None)
      causes
  _ => []

-- The keys, by error, that join the arguments of a call that are each in another's place.
misplacedKeys : List Placed -> Map.Map Int (List String)
misplacedKeys rows =
  let byCall =
    fold
      (acc s => Map.insertWith (++) s.sdCall [s] acc)
      Map.empty
      (flatMap argumentSides rows)
  let keysOf s =
    map
      (t => "\{s.sdCall} places \{t}")
      (s.sdWanted :: optionOr [] (map (t => [t]) s.sdGiven))
  fold
    (acc s => Map.insertWith (++) s.sdError (keysOf s) acc)
    Map.empty
    (flatMap outOfPlace (Map.values byCall))

-- Of the wrong arguments [sides] of one call, those in another's place: each is what
-- another wants.  In a call that has all its arguments another is also what each wants;
-- in one that is short of an argument the rest have moved along, and one type is missing.
-- Two arguments of which only one is what the other wants are two mistakes.
outOfPlace : List Side -> List Side
outOfPlace sides =
  let wanted = Set.fromList (map (s => s.sdWanted) sides)
  let given = Set.fromList (filterMap (s => s.sdGiven) sides)
  let isShort = any (s => isNone s.sdGiven) sides
  let fits s = match s.sdGiven
    None => Set.has s.sdWanted given
    Some t => Set.has t wanted && (isShort || Set.has s.sdWanted given)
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
typesKey : List String -> Clashing -> String
typesKey _ (Mismatched a b) = mismatchKey a b
typesKey _ (AmbiguousGoal msg) = msg
typesKey pairs (MissingImpl iface t) =
  let withNumber = [mismatchKey t "Int", mismatchKey t "Float"]
  match filter (k => contains k pairs) withNumber
    [only] if iface == "Num" => only
    _ => "\{iface} for \{t}"

pairKey : Clashing -> Option String
pairKey (Mismatched a b) = Some (mismatchKey a b)
pairKey (MissingImpl _ _) = None
pairKey (AmbiguousGoal _) = None

mismatchKey : String -> String -> String
mismatchKey a b = if a < b then "\{a} vs \{b}" else "\{b} vs \{a}"

headWord : String -> String
headWord t = optionOr t (head (words t))

-- The types the module declares: an impl one of them lacks is one mistake wherever it is
-- needed.
declaredTypes : List Decl -> OrdMap Unit
declaredTypes decls =
  fold (acc n => omInsert n () acc) omEmpty (filterMap declaredType decls)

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
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "BinderId" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "LetBind" true) (mem "Loc" true) (mem "NameRef" true) (mem "Pat" false) (mem "patBinders" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "childExprs" false) (mem "declBodies" false) (mem "DeclBody" true) (mem "firstExprLoc" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "againOnLines" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "ppMono" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "stdlibOwnsModule" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "Clashing" true) (mem "argumentTypes" false) (mem "clashingTypes" false) (mem "exportedIntHelp" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false) (mem "ModuleSeed" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "indexed" false) (mem "sort" false) (mem "sortOn" false) (mem "unique" false) (mem "zipWith" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "stripPrefix" false) (mem "words" false))))
(DData Private "Clash" () ((variant "Clash" (ConNamed (field "clIndex" (TyCon "Int")) (field "clStart" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "clTypes" (TyCon "Clashing")) (field "clArgument" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))) (field "clHelp" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "reportsByCause" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "reportsByCause" ((PVar "importedIntOf") (PVar "decls") (PVar "diags")) (EMatch (EApp (EApp (EVar "clashesOf") (ELit (LInt 0))) (EVar "diags")) (arm (PList) () (EVar "diags")) (arm (PVar "clashes") () (EBlock (DoLet false false (PVar "causes") (EApp (EApp (EVar "causesAt") (EVar "decls")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart"))) (EVar "clashes")))) (DoLet false false (PVar "reports") (EApp (EApp (EApp (EVar "fold") (EVar "noteGroup")) (EVar "Map.empty")) (EApp (EApp (EVar "flatMap") (EVar "byDiagnosis")) (EApp (EApp (EApp (EVar "grouped") (EVar "decls")) (EVar "causes")) (EVar "clashes"))))) (DoLet false false (PVar "helps") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "noteImportedInt") (EVar "importedIntOf")) (EVar "causes"))) (EVar "Map.empty")) (EVar "clashes"))) (DoExpr (EApp (EApp (EApp (EVar "withReports") (EVar "reports")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "withHelps") (EVar "helps")) (ELit (LInt 0))) (EVar "diags"))))))))
(DTypeSig true "importedInt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "importedInt" ((PVar "mctx") (PVar "seed") (PVar "n")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "seed") "msImportedValues")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))) (arm (PTuple (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) (PCon "Some" (PVar "mid"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "ppMono") (EVar "t")) (ELit (LString "Int"))) (EApp (EVar "not") (EApp (EApp (EVar "stdlibOwnsModule") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")))))) (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))
(DTypeSig false "noteImportedInt" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Clash") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")))))))
(DFunDef false "noteImportedInt" ((PVar "importedIntOf") (PVar "causes") (PVar "helps") (PVar "c")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EApp (EVar "stripPrefix") (EVar "globalMark")) (EVar "b"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes"))))) (DoLet false false (PVar "imported") (EApp (EApp (EVar "findMap") (ELam ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (ETuple (EVar "n") (EVar "mid")))) (EApp (EVar "importedIntOf") (EVar "n"))))) (EVar "bound"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "c") "clTypes") (EVar "imported")) (arm (PTuple (PCon "Mismatched" (PVar "a") (PVar "b")) (PCon "Some" (PTuple (PVar "n") (PVar "mid")))) ((GBool (EBinOp "==" (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "mismatchKey") (ELit (LString "Int"))) (ELit (LString "Float")))))) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EApp (EApp (EVar "exportedIntHelp") (EVar "n")) (EVar "mid"))) (EVar "helps"))) (arm PWild () (EVar "helps"))))))
(DTypeSig false "withHelps" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "withHelps" (PWild PWild (PList)) (EListLit))
(DFunDef false "withHelps" ((PVar "helps") (PVar "i") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") PWild PWild) (EVar "d")) (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "helps")) (arm (PCon "None") () (EVar "d")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EVar "msg")) (EApp (EVar "Some") (EVar "help"))) (EVar "None"))))) (DoExpr (EBinOp "::" (EVar "here") (EApp (EApp (EApp (EVar "withHelps") (EVar "helps")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig false "clashesOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "Clash")))))
(DFunDef false "clashesOf" (PWild (PList)) (EListLit))
(DFunDef false "clashesOf" ((PVar "i") (PCons (PCon "TcDiag" (PVar "code") PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (PVar "msg") (PVar "help") PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "clashingTypes") (EVar "code")) (EVar "msg")) (arm (PCon "Some" (PVar "types")) () (EBinOp "::" (ERecordCreate "Clash" ((fa "clIndex" (EVar "i")) (fa "clStart" (ETuple (EVar "line") (EVar "col"))) (fa "clTypes" (EVar "types")) (fa "clArgument" (EApp (EVar "argumentTypes") (EVar "msg"))) (fa "clHelp" (EVar "help")))) (EApp (EApp (EVar "clashesOf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "clashesOf" ((PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "clashesOf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "byDiagnosis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Clash") (TyCon "Nearness"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Clash") (TyCon "Nearness"))))))
(DFunDef false "byDiagnosis" ((PVar "members")) (EBlock (DoLet false true (PVar "note") (ELam ((PVar "acc")) (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EApp (EVar "fst") (EVar "m")) "clHelp")) (EListLit (EVar "m"))) (EVar "acc"))))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (EVar "note")) (EVar "Map.empty")) (EVar "members"))) (DoLet false false (PVar "diagnoses") (EApp (EApp (EVar "filter") (EVar "isSome")) (EApp (EVar "Map.keys") (EVar "groups")))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "length") (EVar "diagnoses")) (ELit (LInt 1))) (EApp (EVar "Map.values") (EVar "groups")) (EListLit (EVar "members"))))))
(DData Private "Standing" () ((variant "LeftOut" (ConPos)) (variant "StandsFor" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig false "withReports" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "withReports" (PWild PWild (PList)) (EListLit))
(DFunDef false "withReports" ((PVar "reports") (PVar "i") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PVar "later") (EApp (EApp (EApp (EVar "withReports") (EVar "reports")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "reports")) (arm (PCon "None") () (EBinOp "::" (EVar "d") (EVar "later"))) (arm (PCon "Some" (PCon "LeftOut")) () (EVar "later")) (arm (PCon "Some" (PCon "StandsFor" (PVar "lines") (PVar "otherHelp"))) () (EBlock (DoLet false false (PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix")) (EVar "d")) (DoLet false false (PVar "text") (EBinOp "++" (EVar "msg") (EApp (EVar "againOnLines") (EVar "lines")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EVar "text")) (EApp (EApp (EVar "orElse") (EVar "help")) (EVar "otherHelp"))) (EVar "fix")) (EVar "later")))))))))
(DData Private "Nearness" () ((variant "InBinding" (ConPos)) (variant "AtUse" (ConPos)) (variant "AtCall" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Nearness")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InBinding") (PCon "InBinding")) () (EVar "True")) (arm (PTuple (PCon "AtUse") (PCon "AtUse")) () (EVar "True")) (arm (PTuple (PCon "AtCall") (PCon "AtCall")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Nearness")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InBinding") (PCon "InBinding")) () (EVar "Eq")) (arm (PTuple (PCon "InBinding") (PCon "AtUse")) () (EVar "Lt")) (arm (PTuple (PCon "InBinding") (PCon "AtCall")) () (EVar "Lt")) (arm (PTuple (PCon "AtUse") (PCon "InBinding")) () (EVar "Gt")) (arm (PTuple (PCon "AtUse") (PCon "AtUse")) () (EVar "Eq")) (arm (PTuple (PCon "AtUse") (PCon "AtCall")) () (EVar "Lt")) (arm (PTuple (PCon "AtCall") (PCon "InBinding")) () (EVar "Gt")) (arm (PTuple (PCon "AtCall") (PCon "AtUse")) () (EVar "Gt")) (arm (PTuple (PCon "AtCall") (PCon "AtCall")) () (EVar "Eq"))))))
(DTypeSig false "noteGroup" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Clash") (TyCon "Nearness"))) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")))))
(DFunDef false "noteGroup" ((PVar "reports") (PVar "members")) (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "c") (PVar "nearness"))) (ETuple (EVar "nearness") (EFieldAccess (EVar "c") "clStart")))) (EVar "members")) (arm (PCons (PTuple (PVar "nearest") PWild) (PAs "rest" (PCons PWild PWild))) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "rest"))) (DoLet false false (PVar "lineOf") (EBinOp "<<" (EVar "fst") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart")))) (DoLet false false (PVar "lines") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "others") (EApp (EVar "map") (EVar "lineOf"))) (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EApp (EVar "lineOf") (EVar "nearest")))))) (EVar "unique")) (EVar "sort"))) (DoLet false true (PVar "helpThere") (ELam ((PVar "c")) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "clStart") (EFieldAccess (EVar "nearest") "clStart")) (EFieldAccess (EVar "c") "clHelp") (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EVar "LeftOut")) (EVar "acc")))) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "nearest") "clIndex")) (EApp (EApp (EVar "StandsFor") (EVar "lines")) (EApp (EApp (EVar "findMap") (EVar "helpThere")) (EVar "others")))) (EVar "reports"))) (EVar "others"))))) (arm PWild () (EVar "reports"))))
(DData Private "Cause" () ((variant "Bound" (ConPos (TyCon "String"))) (variant "Within" (ConPos (TyCon "String"))) (variant "Applied" (ConPos (TyCon "String"))) (variant "Argument" (ConPos (TyCon "String"))) (variant "Result" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Cause")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Bound" (PVar "$der$a0")) (PCon "Bound" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Within" (PVar "$der$a0")) (PCon "Within" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Applied" (PVar "$der$a0")) (PCon "Applied" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Argument" (PVar "$der$a0")) (PCon "Argument" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Result" (PVar "$der$a0")) (PCon "Result" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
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
(DTypeSig false "localBinding" (TyFun (TyCon "BinderId") (TyCon "String")))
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
(DFunDef false "valueCauses" ((PVar "sites") (PVar "e")) (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" (PVar "binding")) () (EBinOp "::" (EApp (EVar "Bound") (EVar "binding")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "binding")) (EUnOp "!" (EFieldAccess (EVar "sites") "siBinders")))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "argumentCauses" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Cause"))))
(DFunDef false "argumentCauses" ((PVar "e")) (EBinOp "++" (EApp (EVar "headCauses") (EVar "e")) (EApp (EApp (EVar "map") (EVar "Argument")) (EApp (EVar "callsOf") (EVar "e")))))
(DTypeSig false "callsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "callsOf" ((PVar "e")) (EMatch (EApp (EVar "firstExprLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) () (EListLit (EApp (EVar "startKey") (ETuple (EVar "line") (EVar "col"))))) (arm (PCon "None") () (EListLit))))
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
(DData Private "Placed" () ((variant "Placed" (ConPos (TyCon "Clash") (TyApp (TyCon "List") (TyCon "Cause")) (TyCon "String")))) ())
(DTypeSig false "grouped" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyCon "List") (TyCon "Clash")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Clash") (TyCon "Nearness"))))))))
(DFunDef false "grouped" ((PVar "decls") (PVar "causes") (PVar "clashes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "declaredTypes") (EVar "decls"))) (DoLet false false (PVar "pairs") (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (EBinOp "<<" (EVar "pairKey") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clTypes")))) (EVar "clashes")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "Placed") (EVar "c")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes")))) (EApp (EApp (EVar "typesKey") (EVar "pairs")) (EFieldAccess (EVar "c") "clTypes"))))) (EVar "clashes"))) (DoLet false false (PVar "faulty") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "k")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "flatMap") (EVar "withinKeys")) (EVar "rows")))) (DoLet false false (PVar "misplaced") (EApp (EVar "misplacedKeys") (EVar "rows"))) (DoLet false false (PVar "keyed") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rowKeys") (EVar "own")) (EVar "faulty")) (EVar "misplaced"))) (EVar "rows"))) (DoLet false false (PVar "called") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "k")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "flatMap") (EVar "appliedKeys")) (EVar "rows")))) (DoExpr (EApp (EVar "joinedByKey") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "row") (PVar "keys")) (ETuple (EApp (EApp (EVar "nearness") (EVar "called")) (EVar "row")) (EVar "keys")))) (EVar "rows")) (EVar "keyed"))))))
(DTypeSig false "rowKeys" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rowKeys" ((PVar "own") (PVar "faulty") (PVar "misplaced") (PVar "row")) (EBlock (DoLet false false (PCon "Placed" (PVar "c") (PVar "causes") (PVar "types")) (EVar "row")) (DoLet false false (PVar "missing") (EMatch (EFieldAccess (EVar "c") "clTypes") (arm (PCon "MissingImpl" PWild (PVar "t")) ((GBool (EApp (EApp (EVar "omHasKey") (EApp (EVar "headWord") (EVar "t"))) (EVar "own")))) (EListLit (EVar "types"))) (arm (PCon "AmbiguousGoal" PWild) () (EListLit (EVar "types"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " is "))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))))) (arm PWild () (EVar "None"))))) (EVar "causes"))) (DoLet false false (PVar "applied") (EApp (EApp (EVar "filter") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "faulty")))) (EApp (EVar "appliedKeys") (EVar "row")))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EFieldAccess (EVar "c") "clIndex")) (EVar "misplaced")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "missing") (EVar "bound")) (EApp (EVar "withinKeys") (EVar "row"))) (EVar "applied")) (EVar "moved")))))
(DTypeSig false "nearness" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Placed") (TyTuple (TyCon "Clash") (TyCon "Nearness")))))
(DFunDef false "nearness" ((PVar "called") (PVar "row")) (EBlock (DoLet false false (PCon "Placed" (PVar "c") (PVar "causes") PWild) (EVar "row")) (DoLet false false (PVar "isCall") (EApp (EApp (EVar "anyList") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Result" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "causes"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "called")))) (EApp (EVar "withinKeys") (EVar "row"))) (ETuple (EVar "c") (EVar "InBinding")) (EIf (EVar "isCall") (ETuple (EVar "c") (EVar "AtCall")) (ETuple (EVar "c") (EVar "AtUse")))))))
(DData Private "Side" () ((variant "Side" (ConNamed (field "sdError" (TyCon "Int")) (field "sdCall" (TyCon "String")) (field "sdWanted" (TyCon "String")) (field "sdGiven" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "argumentSides" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "Side"))))
(DFunDef false "argumentSides" ((PCon "Placed" (PVar "c") (PVar "causes") PWild)) (EMatch (EFieldAccess (EVar "c") "clTypes") (arm (PCon "Mismatched" (PVar "a") (PVar "b")) () (EBlock (DoLet false false (PTuple (PVar "wanted") (PVar "given")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "a") (EVar "b"))) (EFieldAccess (EVar "c") "clArgument"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Argument" (PVar "call")) () (EApp (EVar "Some") (ERecordCreate "Side" ((fa "sdError" (EFieldAccess (EVar "c") "clIndex")) (fa "sdCall" (EVar "call")) (fa "sdWanted" (EVar "wanted")) (fa "sdGiven" (EApp (EVar "Some") (EVar "given"))))))) (arm (PCon "Result" (PVar "call")) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "t") PWild)) (ERecordCreate "Side" ((fa "sdError" (EFieldAccess (EVar "c") "clIndex")) (fa "sdCall" (EVar "call")) (fa "sdWanted" (EVar "t")) (fa "sdGiven" (EVar "None")))))) (EApp (EApp (EVar "splitOnce") (ELit (LString " -> "))) (EVar "given")))) (arm PWild () (EVar "None"))))) (EVar "causes"))))) (arm PWild () (EListLit))))
(DTypeSig false "misplacedKeys" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "misplacedKeys" ((PVar "rows")) (EBlock (DoLet false false (PVar "byCall") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "s") "sdCall")) (EListLit (EVar "s"))) (EVar "acc")))) (EVar "Map.empty")) (EApp (EApp (EVar "flatMap") (EVar "argumentSides")) (EVar "rows")))) (DoLet false true (PVar "keysOf") (ELam ((PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "sdCall"))) (ELit (LString " places "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))) (EBinOp "::" (EFieldAccess (EVar "s") "sdWanted") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EListLit (EVar "t")))) (EFieldAccess (EVar "s") "sdGiven"))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "s") "sdError")) (EApp (EVar "keysOf") (EVar "s"))) (EVar "acc")))) (EVar "Map.empty")) (EApp (EApp (EVar "flatMap") (EVar "outOfPlace")) (EApp (EVar "Map.values") (EVar "byCall")))))))
(DTypeSig false "outOfPlace" (TyFun (TyApp (TyCon "List") (TyCon "Side")) (TyApp (TyCon "List") (TyCon "Side"))))
(DFunDef false "outOfPlace" ((PVar "sides")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "Set.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "sdWanted"))) (EVar "sides")))) (DoLet false false (PVar "given") (EApp (EVar "Set.fromList") (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "sdGiven"))) (EVar "sides")))) (DoLet false false (PVar "isShort") (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EApp (EVar "isNone") (EFieldAccess (EVar "s") "sdGiven")))) (EVar "sides"))) (DoLet false true (PVar "fits") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sdGiven") (arm (PCon "None") () (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "s") "sdWanted")) (EVar "given"))) (arm (PCon "Some" (PVar "t")) () (EBinOp "&&" (EApp (EApp (EVar "Set.has") (EVar "t")) (EVar "wanted")) (EBinOp "||" (EVar "isShort") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "s") "sdWanted")) (EVar "given")))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (EVar "fits")) (EVar "sides"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "length") (EVar "kept")) (EApp (EVar "length") (EVar "sides"))) (EVar "sides") (EApp (EVar "outOfPlace") (EVar "kept"))))))
(DTypeSig false "withinKeys" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "withinKeys" ((PCon "Placed" PWild (PVar "causes") (PVar "types"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Within" (PVar "b")) () (EApp (EVar "Some") (EApp (EApp (EVar "withinKey") (EVar "types")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EVar "causes")))
(DTypeSig false "appliedKeys" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "appliedKeys" ((PCon "Placed" PWild (PVar "causes") (PVar "types"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Applied" (PVar "b")) () (EApp (EVar "Some") (EApp (EApp (EVar "withinKey") (EVar "types")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EVar "causes")))
(DTypeSig false "withinKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withinKey" ((PVar "types") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " has "))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))))
(DTypeSig false "typesKey" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Clashing") (TyCon "String"))))
(DFunDef false "typesKey" (PWild (PCon "Mismatched" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b")))
(DFunDef false "typesKey" (PWild (PCon "AmbiguousGoal" (PVar "msg"))) (EVar "msg"))
(DFunDef false "typesKey" ((PVar "pairs") (PCon "MissingImpl" (PVar "iface") (PVar "t"))) (EBlock (DoLet false false (PVar "withNumber") (EListLit (EApp (EApp (EVar "mismatchKey") (EVar "t")) (ELit (LString "Int"))) (EApp (EApp (EVar "mismatchKey") (EVar "t")) (ELit (LString "Float"))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "k")) (EApp (EApp (EVar "contains") (EVar "k")) (EVar "pairs")))) (EVar "withNumber")) (arm (PList (PVar "only")) ((GBool (EBinOp "==" (EVar "iface") (ELit (LString "Num"))))) (EVar "only")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))))))
(DTypeSig false "pairKey" (TyFun (TyCon "Clashing") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pairKey" ((PCon "Mismatched" (PVar "a") (PVar "b"))) (EApp (EVar "Some") (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b"))))
(DFunDef false "pairKey" ((PCon "MissingImpl" PWild PWild)) (EVar "None"))
(DFunDef false "pairKey" ((PCon "AmbiguousGoal" PWild)) (EVar "None"))
(DTypeSig false "mismatchKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "mismatchKey" ((PVar "a") (PVar "b")) (EIf (EBinOp "<" (EVar "a") (EVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))
(DTypeSig false "headWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headWord" ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EVar "head") (EApp (EVar "words") (EVar "t")))))
(DTypeSig false "declaredTypes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "declaredTypes" ((PVar "decls")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "filterMap") (EVar "declaredType")) (EVar "decls"))))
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
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "BinderId" true) (mem "Decl" true) (mem "DoStmt" true) (mem "Expr" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "LetBind" true) (mem "Loc" true) (mem "NameRef" true) (mem "Pat" false) (mem "patBinders" false) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "childExprs" false) (mem "declBodies" false) (mem "DeclBody" true) (mem "firstExprLoc" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "againOnLines" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "ppMono" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "stdlibOwnsModule" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "Clashing" true) (mem "argumentTypes" false) (mem "clashingTypes" false) (mem "exportedIntHelp" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false) (mem "ModuleSeed" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "indexed" false) (mem "sort" false) (mem "sortOn" false) (mem "unique" false) (mem "zipWith" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "stripPrefix" false) (mem "words" false))))
(DData Private "Clash" () ((variant "Clash" (ConNamed (field "clIndex" (TyCon "Int")) (field "clStart" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "clTypes" (TyCon "Clashing")) (field "clArgument" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))) (field "clHelp" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "reportsByCause" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "reportsByCause" ((PVar "importedIntOf") (PVar "decls") (PVar "diags")) (EMatch (EApp (EApp (EVar "clashesOf") (ELit (LInt 0))) (EVar "diags")) (arm (PList) () (EVar "diags")) (arm (PVar "clashes") () (EBlock (DoLet false false (PVar "causes") (EApp (EApp (EVar "causesAt") (EVar "decls")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart"))) (EVar "clashes")))) (DoLet false false (PVar "reports") (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteGroup")) (EVar "Map.empty")) (EApp (EApp (EDictApp "flatMap") (EVar "byDiagnosis")) (EApp (EApp (EApp (EVar "grouped") (EVar "decls")) (EVar "causes")) (EVar "clashes"))))) (DoLet false false (PVar "helps") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "noteImportedInt") (EVar "importedIntOf")) (EVar "causes"))) (EVar "Map.empty")) (EVar "clashes"))) (DoExpr (EApp (EApp (EApp (EVar "withReports") (EVar "reports")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "withHelps") (EVar "helps")) (ELit (LInt 0))) (EVar "diags"))))))))
(DTypeSig true "importedInt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleSeed") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "importedInt" ((PVar "mctx") (PVar "seed") (PVar "n")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "seed") "msImportedValues")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))) (arm (PTuple (PCon "Some" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t"))) (PCon "Some" (PVar "mid"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "ppMono") (EVar "t")) (ELit (LString "Int"))) (EApp (EVar "not") (EApp (EApp (EVar "stdlibOwnsModule") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")))))) (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))
(DTypeSig false "noteImportedInt" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Clash") (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")))))))
(DFunDef false "noteImportedInt" ((PVar "importedIntOf") (PVar "causes") (PVar "helps") (PVar "c")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EApp (EVar "stripPrefix") (EVar "globalMark")) (EVar "b"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes"))))) (DoLet false false (PVar "imported") (EApp (EApp (EVar "findMap") (ELam ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (ETuple (EVar "n") (EVar "mid")))) (EApp (EVar "importedIntOf") (EVar "n"))))) (EVar "bound"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "c") "clTypes") (EVar "imported")) (arm (PTuple (PCon "Mismatched" (PVar "a") (PVar "b")) (PCon "Some" (PTuple (PVar "n") (PVar "mid")))) ((GBool (EBinOp "==" (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "mismatchKey") (ELit (LString "Int"))) (ELit (LString "Float")))))) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EApp (EApp (EVar "exportedIntHelp") (EVar "n")) (EVar "mid"))) (EVar "helps"))) (arm PWild () (EVar "helps"))))))
(DTypeSig false "withHelps" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "withHelps" (PWild PWild (PList)) (EListLit))
(DFunDef false "withHelps" ((PVar "helps") (PVar "i") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") PWild PWild) (EVar "d")) (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "helps")) (arm (PCon "None") () (EVar "d")) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EVar "msg")) (EApp (EVar "Some") (EVar "help"))) (EVar "None"))))) (DoExpr (EBinOp "::" (EVar "here") (EApp (EApp (EApp (EVar "withHelps") (EVar "helps")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig false "clashesOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "Clash")))))
(DFunDef false "clashesOf" (PWild (PList)) (EListLit))
(DFunDef false "clashesOf" ((PVar "i") (PCons (PCon "TcDiag" (PVar "code") PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) (PVar "msg") (PVar "help") PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "clashingTypes") (EVar "code")) (EVar "msg")) (arm (PCon "Some" (PVar "types")) () (EBinOp "::" (ERecordCreate "Clash" ((fa "clIndex" (EVar "i")) (fa "clStart" (ETuple (EVar "line") (EVar "col"))) (fa "clTypes" (EVar "types")) (fa "clArgument" (EApp (EVar "argumentTypes") (EVar "msg"))) (fa "clHelp" (EVar "help")))) (EApp (EApp (EVar "clashesOf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))) (arm (PVar "$guard$miss") () (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "clashesOf" ((PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "clashesOf") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "byDiagnosis" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Clash") (TyCon "Nearness"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Clash") (TyCon "Nearness"))))))
(DFunDef false "byDiagnosis" ((PVar "members")) (EBlock (DoLet false true (PVar "note") (ELam ((PVar "acc")) (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EApp (EVar "fst") (EVar "m")) "clHelp")) (EListLit (EVar "m"))) (EVar "acc"))))) (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (EVar "note")) (EVar "Map.empty")) (EVar "members"))) (DoLet false false (PVar "diagnoses") (EApp (EApp (EMethodRef "filter") (EVar "isSome")) (EApp (EVar "Map.keys") (EVar "groups")))) (DoExpr (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "diagnoses")) (ELit (LInt 1))) (EApp (EVar "Map.values") (EVar "groups")) (EListLit (EVar "members"))))))
(DData Private "Standing" () ((variant "LeftOut" (ConPos)) (variant "StandsFor" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig false "withReports" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "withReports" (PWild PWild (PList)) (EListLit))
(DFunDef false "withReports" ((PVar "reports") (PVar "i") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PVar "later") (EApp (EApp (EApp (EVar "withReports") (EVar "reports")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "Map.get") (EVar "i")) (EVar "reports")) (arm (PCon "None") () (EBinOp "::" (EVar "d") (EVar "later"))) (arm (PCon "Some" (PCon "LeftOut")) () (EVar "later")) (arm (PCon "Some" (PCon "StandsFor" (PVar "lines") (PVar "otherHelp"))) () (EBlock (DoLet false false (PCon "TcDiag" (PVar "code") (PVar "sev") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix")) (EVar "d")) (DoLet false false (PVar "text") (EBinOp "++" (EVar "msg") (EApp (EVar "againOnLines") (EVar "lines")))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (EVar "sev")) (EVar "loc")) (EVar "text")) (EApp (EApp (EMethodRef "orElse") (EVar "help")) (EVar "otherHelp"))) (EVar "fix")) (EVar "later")))))))))
(DData Private "Nearness" () ((variant "InBinding" (ConPos)) (variant "AtUse" (ConPos)) (variant "AtCall" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Nearness")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InBinding") (PCon "InBinding")) () (EVar "True")) (arm (PTuple (PCon "AtUse") (PCon "AtUse")) () (EVar "True")) (arm (PTuple (PCon "AtCall") (PCon "AtCall")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Nearness")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InBinding") (PCon "InBinding")) () (EVar "Eq")) (arm (PTuple (PCon "InBinding") (PCon "AtUse")) () (EVar "Lt")) (arm (PTuple (PCon "InBinding") (PCon "AtCall")) () (EVar "Lt")) (arm (PTuple (PCon "AtUse") (PCon "InBinding")) () (EVar "Gt")) (arm (PTuple (PCon "AtUse") (PCon "AtUse")) () (EVar "Eq")) (arm (PTuple (PCon "AtUse") (PCon "AtCall")) () (EVar "Lt")) (arm (PTuple (PCon "AtCall") (PCon "InBinding")) () (EVar "Gt")) (arm (PTuple (PCon "AtCall") (PCon "AtUse")) () (EVar "Gt")) (arm (PTuple (PCon "AtCall") (PCon "AtCall")) () (EVar "Eq"))))))
(DTypeSig false "noteGroup" (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Clash") (TyCon "Nearness"))) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyCon "Standing")))))
(DFunDef false "noteGroup" ((PVar "reports") (PVar "members")) (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "c") (PVar "nearness"))) (ETuple (EVar "nearness") (EFieldAccess (EVar "c") "clStart")))) (EVar "members")) (arm (PCons (PTuple (PVar "nearest") PWild) (PAs "rest" (PCons PWild PWild))) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "rest"))) (DoLet false false (PVar "lineOf") (EBinOp "<<" (EVar "fst") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clStart")))) (DoLet false false (PVar "lines") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "others") (EApp (EMethodRef "map") (EVar "lineOf"))) (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EApp (EVar "lineOf") (EVar "nearest")))))) (EVar "unique")) (EVar "sort"))) (DoLet false true (PVar "helpThere") (ELam ((PVar "c")) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "clStart") (EFieldAccess (EVar "nearest") "clStart")) (EFieldAccess (EVar "c") "clHelp") (EVar "None")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "c") "clIndex")) (EVar "LeftOut")) (EVar "acc")))) (EApp (EApp (EApp (EVar "Map.insert") (EFieldAccess (EVar "nearest") "clIndex")) (EApp (EApp (EVar "StandsFor") (EVar "lines")) (EApp (EApp (EVar "findMap") (EVar "helpThere")) (EVar "others")))) (EVar "reports"))) (EVar "others"))))) (arm PWild () (EVar "reports"))))
(DData Private "Cause" () ((variant "Bound" (ConPos (TyCon "String"))) (variant "Within" (ConPos (TyCon "String"))) (variant "Applied" (ConPos (TyCon "String"))) (variant "Argument" (ConPos (TyCon "String"))) (variant "Result" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Cause")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Bound" (PVar "$der$a0")) (PCon "Bound" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Within" (PVar "$der$a0")) (PCon "Within" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Applied" (PVar "$der$a0")) (PCon "Applied" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Argument" (PVar "$der$a0")) (PCon "Argument" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Result" (PVar "$der$a0")) (PCon "Result" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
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
(DTypeSig false "localBinding" (TyFun (TyCon "BinderId") (TyCon "String")))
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
(DFunDef false "valueCauses" ((PVar "sites") (PVar "e")) (EMatch (EApp (EVar "occurrence") (EVar "e")) (arm (PCon "Some" (PVar "binding")) () (EBinOp "::" (EApp (EVar "Bound") (EVar "binding")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "binding")) (EUnOp "!" (EFieldAccess (EVar "sites") "siBinders")))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "argumentCauses" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Cause"))))
(DFunDef false "argumentCauses" ((PVar "e")) (EBinOp "++" (EApp (EVar "headCauses") (EVar "e")) (EApp (EApp (EMethodRef "map") (EVar "Argument")) (EApp (EVar "callsOf") (EVar "e")))))
(DTypeSig false "callsOf" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "callsOf" ((PVar "e")) (EMatch (EApp (EVar "firstExprLoc") (EVar "e")) (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) () (EListLit (EApp (EVar "startKey") (ETuple (EVar "line") (EVar "col"))))) (arm (PCon "None") () (EListLit))))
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
(DData Private "Placed" () ((variant "Placed" (ConPos (TyCon "Clash") (TyApp (TyCon "List") (TyCon "Cause")) (TyCon "String")))) ())
(DTypeSig false "grouped" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Cause"))) (TyFun (TyApp (TyCon "List") (TyCon "Clash")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "Clash") (TyCon "Nearness"))))))))
(DFunDef false "grouped" ((PVar "decls") (PVar "causes") (PVar "clashes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "declaredTypes") (EVar "decls"))) (DoLet false false (PVar "pairs") (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (EBinOp "<<" (EVar "pairKey") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "clTypes")))) (EVar "clashes")))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "Placed") (EVar "c")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "startKey") (EFieldAccess (EVar "c") "clStart"))) (EVar "causes")))) (EApp (EApp (EVar "typesKey") (EVar "pairs")) (EFieldAccess (EVar "c") "clTypes"))))) (EVar "clashes"))) (DoLet false false (PVar "faulty") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "k")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EDictApp "flatMap") (EVar "withinKeys")) (EVar "rows")))) (DoLet false false (PVar "misplaced") (EApp (EVar "misplacedKeys") (EVar "rows"))) (DoLet false false (PVar "keyed") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rowKeys") (EVar "own")) (EVar "faulty")) (EVar "misplaced"))) (EVar "rows"))) (DoLet false false (PVar "called") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "k")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EDictApp "flatMap") (EVar "appliedKeys")) (EVar "rows")))) (DoExpr (EApp (EVar "joinedByKey") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "row") (PVar "keys")) (ETuple (EApp (EApp (EVar "nearness") (EVar "called")) (EVar "row")) (EVar "keys")))) (EVar "rows")) (EVar "keyed"))))))
(DTypeSig false "rowKeys" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rowKeys" ((PVar "own") (PVar "faulty") (PVar "misplaced") (PVar "row")) (EBlock (DoLet false false (PCon "Placed" (PVar "c") (PVar "causes") (PVar "types")) (EVar "row")) (DoLet false false (PVar "missing") (EMatch (EFieldAccess (EVar "c") "clTypes") (arm (PCon "MissingImpl" PWild (PVar "t")) ((GBool (EApp (EApp (EVar "omHasKey") (EApp (EVar "headWord") (EVar "t"))) (EVar "own")))) (EListLit (EVar "types"))) (arm (PCon "AmbiguousGoal" PWild) () (EListLit (EVar "types"))) (arm PWild () (EListLit)))) (DoLet false false (PVar "bound") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Bound" (PVar "b")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " is "))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))))) (arm PWild () (EVar "None"))))) (EVar "causes"))) (DoLet false false (PVar "applied") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "faulty")))) (EApp (EVar "appliedKeys") (EVar "row")))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EFieldAccess (EVar "c") "clIndex")) (EVar "misplaced")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "missing") (EVar "bound")) (EApp (EVar "withinKeys") (EVar "row"))) (EVar "applied")) (EVar "moved")))))
(DTypeSig false "nearness" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Placed") (TyTuple (TyCon "Clash") (TyCon "Nearness")))))
(DFunDef false "nearness" ((PVar "called") (PVar "row")) (EBlock (DoLet false false (PCon "Placed" (PVar "c") (PVar "causes") PWild) (EVar "row")) (DoLet false false (PVar "isCall") (EApp (EApp (EVar "anyList") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Result" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "causes"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "called")))) (EApp (EVar "withinKeys") (EVar "row"))) (ETuple (EVar "c") (EVar "InBinding")) (EIf (EVar "isCall") (ETuple (EVar "c") (EVar "AtCall")) (ETuple (EVar "c") (EVar "AtUse")))))))
(DData Private "Side" () ((variant "Side" (ConNamed (field "sdError" (TyCon "Int")) (field "sdCall" (TyCon "String")) (field "sdWanted" (TyCon "String")) (field "sdGiven" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "argumentSides" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "Side"))))
(DFunDef false "argumentSides" ((PCon "Placed" (PVar "c") (PVar "causes") PWild)) (EMatch (EFieldAccess (EVar "c") "clTypes") (arm (PCon "Mismatched" (PVar "a") (PVar "b")) () (EBlock (DoLet false false (PTuple (PVar "wanted") (PVar "given")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "a") (EVar "b"))) (EFieldAccess (EVar "c") "clArgument"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Argument" (PVar "call")) () (EApp (EVar "Some") (ERecordCreate "Side" ((fa "sdError" (EFieldAccess (EVar "c") "clIndex")) (fa "sdCall" (EVar "call")) (fa "sdWanted" (EVar "wanted")) (fa "sdGiven" (EApp (EVar "Some") (EVar "given"))))))) (arm (PCon "Result" (PVar "call")) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "t") PWild)) (ERecordCreate "Side" ((fa "sdError" (EFieldAccess (EVar "c") "clIndex")) (fa "sdCall" (EVar "call")) (fa "sdWanted" (EVar "t")) (fa "sdGiven" (EVar "None")))))) (EApp (EApp (EVar "splitOnce") (ELit (LString " -> "))) (EVar "given")))) (arm PWild () (EVar "None"))))) (EVar "causes"))))) (arm PWild () (EListLit))))
(DTypeSig false "misplacedKeys" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyApp (TyCon "Map.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "misplacedKeys" ((PVar "rows")) (EBlock (DoLet false false (PVar "byCall") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "s") "sdCall")) (EListLit (EVar "s"))) (EVar "acc")))) (EVar "Map.empty")) (EApp (EApp (EDictApp "flatMap") (EVar "argumentSides")) (EVar "rows")))) (DoLet false true (PVar "keysOf") (ELam ((PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "sdCall"))) (ELit (LString " places "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))) (EBinOp "::" (EFieldAccess (EVar "s") "sdWanted") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EListLit (EVar "t")))) (EFieldAccess (EVar "s") "sdGiven"))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "Map.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "s") "sdError")) (EApp (EVar "keysOf") (EVar "s"))) (EVar "acc")))) (EVar "Map.empty")) (EApp (EApp (EDictApp "flatMap") (EVar "outOfPlace")) (EApp (EVar "Map.values") (EVar "byCall")))))))
(DTypeSig false "outOfPlace" (TyFun (TyApp (TyCon "List") (TyCon "Side")) (TyApp (TyCon "List") (TyCon "Side"))))
(DFunDef false "outOfPlace" ((PVar "sides")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "Set.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "sdWanted"))) (EVar "sides")))) (DoLet false false (PVar "given") (EApp (EVar "Set.fromList") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "sdGiven"))) (EVar "sides")))) (DoLet false false (PVar "isShort") (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EApp (EVar "isNone") (EFieldAccess (EVar "s") "sdGiven")))) (EVar "sides"))) (DoLet false true (PVar "fits") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sdGiven") (arm (PCon "None") () (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "s") "sdWanted")) (EVar "given"))) (arm (PCon "Some" (PVar "t")) () (EBinOp "&&" (EApp (EApp (EVar "Set.has") (EVar "t")) (EVar "wanted")) (EBinOp "||" (EVar "isShort") (EApp (EApp (EVar "Set.has") (EFieldAccess (EVar "s") "sdWanted")) (EVar "given")))))))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (EVar "fits")) (EVar "sides"))) (DoExpr (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "kept")) (EApp (EMethodRef "length") (EVar "sides"))) (EVar "sides") (EApp (EVar "outOfPlace") (EVar "kept"))))))
(DTypeSig false "withinKeys" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "withinKeys" ((PCon "Placed" PWild (PVar "causes") (PVar "types"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Within" (PVar "b")) () (EApp (EVar "Some") (EApp (EApp (EVar "withinKey") (EVar "types")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EVar "causes")))
(DTypeSig false "appliedKeys" (TyFun (TyCon "Placed") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "appliedKeys" ((PCon "Placed" PWild (PVar "causes") (PVar "types"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cause")) (EMatch (EVar "cause") (arm (PCon "Applied" (PVar "b")) () (EApp (EVar "Some") (EApp (EApp (EVar "withinKey") (EVar "types")) (EVar "b")))) (arm PWild () (EVar "None"))))) (EVar "causes")))
(DTypeSig false "withinKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "withinKey" ((PVar "types") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " has "))) (EApp (EVar "$core.display") (EVar "types"))) (ELit (LString ""))))
(DTypeSig false "typesKey" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Clashing") (TyCon "String"))))
(DFunDef false "typesKey" (PWild (PCon "Mismatched" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b")))
(DFunDef false "typesKey" (PWild (PCon "AmbiguousGoal" (PVar "msg"))) (EVar "msg"))
(DFunDef false "typesKey" ((PVar "pairs") (PCon "MissingImpl" (PVar "iface") (PVar "t"))) (EBlock (DoLet false false (PVar "withNumber") (EListLit (EApp (EApp (EVar "mismatchKey") (EVar "t")) (ELit (LString "Int"))) (EApp (EApp (EVar "mismatchKey") (EVar "t")) (ELit (LString "Float"))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "k")) (EApp (EApp (EVar "contains") (EVar "k")) (EVar "pairs")))) (EVar "withNumber")) (arm (PList (PVar "only")) ((GBool (EBinOp "==" (EVar "iface") (ELit (LString "Num"))))) (EVar "only")) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))))))
(DTypeSig false "pairKey" (TyFun (TyCon "Clashing") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pairKey" ((PCon "Mismatched" (PVar "a") (PVar "b"))) (EApp (EVar "Some") (EApp (EApp (EVar "mismatchKey") (EVar "a")) (EVar "b"))))
(DFunDef false "pairKey" ((PCon "MissingImpl" PWild PWild)) (EVar "None"))
(DFunDef false "pairKey" ((PCon "AmbiguousGoal" PWild)) (EVar "None"))
(DTypeSig false "mismatchKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "mismatchKey" ((PVar "a") (PVar "b")) (EIf (EBinOp "<" (EVar "a") (EVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " vs "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))))
(DTypeSig false "headWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "headWord" ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EVar "head") (EApp (EVar "words") (EVar "t")))))
(DTypeSig false "declaredTypes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "declaredTypes" ((PVar "decls")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EMethodRef "filterMap") (EVar "declaredType")) (EVar "decls"))))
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
