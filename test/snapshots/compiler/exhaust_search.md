# META
source_lines=327
stages=DESUGAR,MARK
# SOURCE
-- Whether some value matches a vector of patterns and no row of a matrix, for a matrix the
-- direct recursion of `frontend.exhaust` is too slow on: it decides a column at a time
-- from the left, so a match over many columns can take it time exponential in their
-- number.
--
-- The search answers the same question in an order of its own choice: a column that needs
-- no case split is decided first, a column that needs one is taken from the row with the
-- fewest conditions left, and a matrix met before is answered from a table.  The question
-- is co-NP-complete (Sekar, Ramesh and Ramakrishnan 1995), so some matrices still take
-- exponential time: the search has a budget, and says when it ran out.
--
-- The column choice is the "necessity" heuristic of Maranget, "Compiling pattern matching
-- to good decision trees" (2008).
--
-- Closure rule: this module may import `frontend.ast` and `support`; `frontend.exhaust`
-- imports it.

import frontend.ast.{Lit(..), Pat(..)}
import hash_map as HashMap
import hash_map.{HashMap}
import list.{findMap, replicate, zipWith}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omKeys}
import support.util.{allList, anyList, isEmptyL, joinWith, listLen, reverseL}

-- A pattern of the matrix.  Equal patterns have one number, by which a matrix is known
-- again; the literals `litKey` tells apart are the ones no value matches both of.
-- `CNever` is a pattern the matrix cannot name the values of, a range.
data Cell =
  | CAny
  | CNever
  | CCon Int String (List Cell)
  | CLit Int
  | COr Int (List Cell)

-- What a search knows of the types it meets, its budget and its tables: [seArity] and
-- [seSiblings] are the oracle's `oGetArity` and `oGetCtorSiblings`, [seBudget] counts the
-- cells still to be read, [seNumbers] numbers the patterns and [seKnown] holds the
-- matrices answered.
export data Search = Search {
  seArity : String -> Int,
  seSiblings : String -> Option (List String),
  seBudget : Ref Int,
  seNumbers : HashMap String Int,
  seKnown : HashMap String Bool,
}

export
newSearch : (String -> Int) -> (String -> Option (List String)) -> Int -> Search
newSearch arity siblings budget = Search {
  seArity = arity,
  seSiblings = siblings,
  seBudget = Ref budget,
  seNumbers = HashMap.new (),
  seKnown = HashMap.new (),
}

-- Whether the search ran out of its budget: its answers since are no answers.
export
searchSpent : Search -> Bool
searchSpent s = !s.seBudget <= 0

-- Whether some value vector matches [query] and none of [rows], patterns in the
-- canonical form `exhaust.desugarPat` gives.  `True` once the budget is spent.
export
searchUseful : Search -> List (List Pat) -> List Pat -> Bool
searchUseful s rows query =
  decide s (map (map (cellOf s CNever)) rows) (map (cellOf s CAny) query)

-- ── cells ───────────────────────────────────────────────────────────────────

-- The cell of a pattern, with [range] for a range in it: a range of a row covers no value
-- the matrix can name, and one of the query asks for any.
cellOf : Search -> Cell -> Pat -> Cell
cellOf s range (PCon c _ args) =
  let cells = map (cellOf s range) args
  CCon (numberOf s "c\{c} \{cellsKey cells}") c cells
cellOf s _ (PLit l) = CLit (numberOf s (litKey l))
cellOf s range (POr alts) = orCell s (map (cellOf s range) alts)
cellOf _ range (PRng _ _ _) = range
cellOf _ _ (PWild | PVar _ _ _) = CAny
cellOf _ _ (PCons _ _ | PTuple _ | PList _ | PAs _ _ _ _ | PRec _ _ _ _ | PAnn _ _ | PLoc _ _) =
  panic "internal error: a pattern of the match matrix is not canonical"

orCell : Search -> List Cell -> Cell
orCell s alts =
  if anyList isAny alts then
    CAny
  else match alternatives alts
    [] => CNever
    [c] => c
    cells => COr (numberOf s "o \{cellsKey cells}") cells

isAny : Cell -> Bool
isAny CAny = True
isAny _ = False

-- The alternatives a value can take, an alternative that is an or-pattern itself as its
-- own.
alternatives : List Cell -> List Cell
alternatives [] = []
alternatives (CNever :: rest) = alternatives rest
alternatives ((COr _ inner) :: rest) = inner ++ alternatives rest
alternatives (c :: rest) = c :: alternatives rest

numberOf : Search -> String -> Int
numberOf s key = match HashMap.get key s.seNumbers
  Some n => n
  None =>
    let n = HashMap.size s.seNumbers + 2
    HashMap.insertInPlace key n s.seNumbers
    n

cellNumber : Cell -> Int
cellNumber CAny = 0
cellNumber CNever = 1
cellNumber (CCon n _ _) = n
cellNumber (CLit n) = n
cellNumber (COr n _) = n

cellsKey : List Cell -> String
cellsKey cells = joinWith " " (map (c => intToString (cellNumber c)) cells)

-- `exhaust.litEq` as equality of texts: a byte and an integer of one value are one, and so
-- are the two zeros.
litKey : Lit -> String
litKey (LInt n | LByte n) = "i\{intToString n}"
litKey (LFloat f) = if f == 0.0 then "f0" else "f\{floatToString f}"
litKey (LString t) = "s\{t}"
litKey (LChar c) = "h\{c}"
litKey (LBool b) = "b\{b}"
litKey LUnit = "u"
litKey (LU64 hi lo) = "w\{intToString hi} \{intToString lo}"
litKey (LI64 hi lo) = "l\{intToString hi} \{intToString lo}"

-- ── the search ──────────────────────────────────────────────────────────────

-- What the rows hold at one column: the constructors that head them and how many rows are
-- no wildcard there.
data Column = Column { coHeads : OrdMap Unit, coUsed : Int }

-- What becomes of a column.  `Drop`: no row reads it.  `OpenOnly`: a value escapes every
-- row that reads it, one of a constructor no row names or of a type without a constructor
-- set, so the rows that do not read it are left.  `Into`: the query asks for this one
-- constructor, whose arguments take the column's place, or this literal.  `Split`: each of
-- these cells the query stands for has its own answer.
data Step = Drop | OpenOnly | Into Cell | Split (List Cell)

decide : Search -> List (List Cell) -> List Cell -> Bool
decide s rows0 query
  | searchSpent s = True
  | otherwise =
    let rows = filter (r => not (anyList isNever r)) rows0
    let width = 1 + listLen query
    s.seBudget := !s.seBudget - width * (1 + listLen rows)
    if isEmptyL rows then
      True
    else if anyList (allList isAny) rows then
      False
    else
      let steps = zipWith (stepOf s) query (columnsOf query rows)
      if allList isSplit steps then
        splitOne s rows query steps
      else
        let (rows2, query2) = takeSteps s (firstInto steps) rows query
        decide s rows2 query2

isNever : Cell -> Bool
isNever CNever = True
isNever _ = False

isSplit : Step -> Bool
isSplit (Split _) = True
isSplit _ = False

columnsOf : List Cell -> List (List Cell) -> List Column
columnsOf query rows =
  fold
    (cols row => zipWith noteCell cols row)
    (map (_ => Column { coHeads = omEmpty, coUsed = 0 }) query)
    rows

noteCell : Column -> Cell -> Column
noteCell col CAny = col
noteCell col cell = Column {
  coHeads = noteHead cell col.coHeads,
  coUsed = col.coUsed + 1,
}

noteHead : Cell -> OrdMap Unit -> OrdMap Unit
noteHead (CCon _ c _) heads =
  if omHasKey c heads then heads else omInsert c () heads
noteHead (COr _ alts) heads = fold (acc a => noteHead a acc) heads alts
noteHead (CAny | CNever | CLit _) heads = heads

stepOf : Search -> Cell -> Column -> Step
stepOf s asked col
  | col.coUsed == 0 = Drop
  | otherwise = match asked
    CCon _ _ _ | CLit _ => Into asked
    COr _ alts => intoOrSplit alts
    CAny | CNever => match findMap s.seSiblings (omKeys col.coHeads)
      Some ctors if allList (c => omHasKey c col.coHeads) ctors =>
        intoOrSplit (map (openCon s) ctors)
      _ => OpenOnly

intoOrSplit : List Cell -> Step
intoOrSplit [cell] = Into cell
intoOrSplit cells = Split cells

-- The constructor [c] over any arguments, as a query.
openCon : Search -> String -> Cell
openCon s c = CCon 0 c (replicate (s.seArity c) CAny)

-- [steps] with every `Into` after the first left for later: an or-pattern there can turn
-- one row into several, and two such columns at once into their product.
firstInto : List Step -> List Step
firstInto [] = []
firstInto ((Into c) :: rest) = Into c :: map later rest
  where
    later (Into _) = Split []
    later step = step
firstInto (step :: rest) = step :: firstInto rest

-- The rows and the query after [steps]; a column to split stays.
takeSteps : Search ->
  List Step ->
  List (List Cell) ->
  List Cell ->
  (List (List Cell), List Cell)
takeSteps _ steps rows query = (
  flatMap (rowAfter steps) rows,
  flatMap identity (zipWith queryAfter steps query),
)

queryAfter : Step -> Cell -> List Cell
queryAfter Drop _ = []
queryAfter OpenOnly _ = []
queryAfter (Into cell) _ = argsOf cell
queryAfter (Split _) asked = [asked]

argsOf : Cell -> List Cell
argsOf (CCon _ _ args) = args
argsOf _ = []

-- The rows [row] leaves: none when it cannot match, and one for each alternative of an
-- or-pattern that can.
rowAfter : List Step -> List Cell -> List (List Cell)
rowAfter (step :: steps) (cell :: cells) =
  let rest = rowAfter steps cells
  match step
    Drop => rest
    OpenOnly => if isAny cell then rest else []
    Split _ => map (cell :: _) rest
    Into asked => flatMap (args => map (args ++ _) rest) (matching asked cell)
rowAfter _ _ = [[]]

-- The argument cells with which [cell] matches a value of [asked], one list for each of
-- its alternatives that can.
matching : Cell -> Cell -> List (List Cell)
matching asked CAny = [map (_ => CAny) (argsOf asked)]
matching (CCon _ c _) (CCon _ d args) = if c == d then [args] else []
matching (CLit n) (CLit m) = if n == m then [[]] else []
matching asked (COr _ alts) = flatMap (matching asked) alts
matching _ _ = []

-- Every column is one to split: the matrix is looked up, and else split at one column.
splitOne : Search -> List (List Cell) -> List Cell -> List Step -> Bool
splitOne s rows0 query steps =
  let (rows, keys) = distinctRows rows0
  let key = "\{cellsKey query}|\{joinWith "|" (omKeys keys)}"
  match HashMap.get key s.seKnown
    Some answer => answer
    None =>
      let at = columnToSplit steps rows
      let answer =
        anyList (cell => decideAt s rows query at cell) (cellsAt at steps)
      if not (searchSpent s) then HashMap.insertInPlace key answer s.seKnown
      answer

-- [rows] without the repeated ones, and their keys.
distinctRows : List (List Cell) -> (List (List Cell), OrdMap Unit)
distinctRows rows =
  let (kept, keys) =
    fold
      ((acc, seen) row =>
        let key = cellsKey row
        if omHasKey key seen then
          (acc, seen)
        else
          (row :: acc, omInsert key () seen))
      ([], omEmpty)
      rows
  (reverseL kept, keys)

decideAt : Search -> List (List Cell) -> List Cell -> Int -> Cell -> Bool
decideAt s rows query at cell =
  let steps =
    map (i => if i == at then Into cell else Split []) [0..listLen query]
  let (rows2, query2) = takeSteps s steps rows query
  decide s rows2 query2

cellsAt : Int -> List Step -> List Cell
cellsAt _ [] = []
cellsAt 0 ((Split cells) :: _) = cells
cellsAt n (_ :: rest) = cellsAt (n - 1) rest

-- The column with the fewest cases among those the row with the fewest conditions reads:
-- each case that row does not cover is one condition nearer to an answer, and the one it
-- may cover is decided when it has no other.
columnToSplit : List Step -> List (List Cell) -> Int
columnToSplit steps rows =
  let conditions row = listLen (filter (c => not (isAny c)) row)
  let shortest =
    fold
      ((best, least) row =>
        let n = conditions row
        if least < 0 || n < least then (row, n) else (best, least))
      ([], 0 - 1)
      rows
  narrowest 0 steps (fst shortest) 0 (0 - 1)

narrowest : Int -> List Step -> List Cell -> Int -> Int -> Int
narrowest i ((Split cells) :: steps) (cell :: row) best least
  | not (isAny cell) && (least < 0 || listLen cells < least) =
    narrowest (i + 1) steps row i (listLen cells)
  | otherwise = narrowest (i + 1) steps row best least
narrowest _ _ _ best _ = best
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true))))
(DUse false (UseAlias ("hash_map") "HashMap"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "replicate" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "isEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DData Private "Cell" () ((variant "CAny" (ConPos)) (variant "CNever" (ConPos)) (variant "CCon" (ConPos (TyCon "Int") (TyCon "String") (TyApp (TyCon "List") (TyCon "Cell")))) (variant "CLit" (ConPos (TyCon "Int"))) (variant "COr" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "Cell"))))) ())
(DData Abstract "Search" () ((variant "Search" (ConNamed (field "seArity" (TyFun (TyCon "String") (TyCon "Int"))) (field "seSiblings" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))) (field "seBudget" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "seNumbers" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int"))) (field "seKnown" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Bool")))))) ())
(DTypeSig true "newSearch" (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Int") (TyCon "Search")))))
(DFunDef false "newSearch" ((PVar "arity") (PVar "siblings") (PVar "budget")) (ERecordCreate "Search" ((fa "seArity" (EVar "arity")) (fa "seSiblings" (EVar "siblings")) (fa "seBudget" (EApp (EVar "Ref") (EVar "budget"))) (fa "seNumbers" (EApp (EVar "HashMap.new") (ELit LUnit))) (fa "seKnown" (EApp (EVar "HashMap.new") (ELit LUnit))))))
(DTypeSig true "searchSpent" (TyFun (TyCon "Search") (TyCon "Bool")))
(DFunDef false "searchSpent" ((PVar "s")) (EBinOp "<=" (EUnOp "!" (EFieldAccess (EVar "s") "seBudget")) (ELit (LInt 0))))
(DTypeSig true "searchUseful" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))))
(DFunDef false "searchUseful" ((PVar "s") (PVar "rows") (PVar "query")) (EApp (EApp (EApp (EVar "decide") (EVar "s")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EApp (EVar "cellOf") (EVar "s")) (EVar "CNever")))) (EVar "rows"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "cellOf") (EVar "s")) (EVar "CAny"))) (EVar "query"))))
(DTypeSig false "cellOf" (TyFun (TyCon "Search") (TyFun (TyCon "Cell") (TyFun (TyCon "Pat") (TyCon "Cell")))))
(DFunDef false "cellOf" ((PVar "s") (PVar "range") (PCon "PCon" (PVar "c") PWild (PVar "args"))) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "map") (EApp (EApp (EVar "cellOf") (EVar "s")) (EVar "range"))) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "CCon") (EApp (EApp (EVar "numberOf") (EVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "cellsKey") (EVar "cells")))) (ELit (LString ""))))) (EVar "c")) (EVar "cells")))))
(DFunDef false "cellOf" ((PVar "s") PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "CLit") (EApp (EApp (EVar "numberOf") (EVar "s")) (EApp (EVar "litKey") (EVar "l")))))
(DFunDef false "cellOf" ((PVar "s") (PVar "range") (PCon "POr" (PVar "alts"))) (EApp (EApp (EVar "orCell") (EVar "s")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "cellOf") (EVar "s")) (EVar "range"))) (EVar "alts"))))
(DFunDef false "cellOf" (PWild (PVar "range") (PCon "PRng" PWild PWild PWild)) (EVar "range"))
(DFunDef false "cellOf" (PWild PWild (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild))) (EVar "CAny"))
(DFunDef false "cellOf" (PWild PWild (POr (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild) (PCon "PAs" PWild PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EApp (EVar "panic") (ELit (LString "internal error: a pattern of the match matrix is not canonical"))))
(DTypeSig false "orCell" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyCon "Cell"))))
(DFunDef false "orCell" ((PVar "s") (PVar "alts")) (EIf (EApp (EApp (EVar "anyList") (EVar "isAny")) (EVar "alts")) (EVar "CAny") (EMatch (EApp (EVar "alternatives") (EVar "alts")) (arm (PList) () (EVar "CNever")) (arm (PList (PVar "c")) () (EVar "c")) (arm (PVar "cells") () (EApp (EApp (EVar "COr") (EApp (EApp (EVar "numberOf") (EVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "o ")) (EApp (EVar "$core.display") (EApp (EVar "cellsKey") (EVar "cells")))) (ELit (LString ""))))) (EVar "cells"))))))
(DTypeSig false "isAny" (TyFun (TyCon "Cell") (TyCon "Bool")))
(DFunDef false "isAny" ((PCon "CAny")) (EVar "True"))
(DFunDef false "isAny" (PWild) (EVar "False"))
(DTypeSig false "alternatives" (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyApp (TyCon "List") (TyCon "Cell"))))
(DFunDef false "alternatives" ((PList)) (EListLit))
(DFunDef false "alternatives" ((PCons (PCon "CNever") (PVar "rest"))) (EApp (EVar "alternatives") (EVar "rest")))
(DFunDef false "alternatives" ((PCons (PCon "COr" PWild (PVar "inner")) (PVar "rest"))) (EBinOp "++" (EVar "inner") (EApp (EVar "alternatives") (EVar "rest"))))
(DFunDef false "alternatives" ((PCons (PVar "c") (PVar "rest"))) (EBinOp "::" (EVar "c") (EApp (EVar "alternatives") (EVar "rest"))))
(DTypeSig false "numberOf" (TyFun (TyCon "Search") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "numberOf" ((PVar "s") (PVar "key")) (EMatch (EApp (EApp (EVar "HashMap.get") (EVar "key")) (EFieldAccess (EVar "s") "seNumbers")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EBinOp "+" (EApp (EVar "HashMap.size") (EFieldAccess (EVar "s") "seNumbers")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EApp (EVar "HashMap.insertInPlace") (EVar "key")) (EVar "n")) (EFieldAccess (EVar "s") "seNumbers"))) (DoExpr (EVar "n"))))))
(DTypeSig false "cellNumber" (TyFun (TyCon "Cell") (TyCon "Int")))
(DFunDef false "cellNumber" ((PCon "CAny")) (ELit (LInt 0)))
(DFunDef false "cellNumber" ((PCon "CNever")) (ELit (LInt 1)))
(DFunDef false "cellNumber" ((PCon "CCon" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "cellNumber" ((PCon "CLit" (PVar "n"))) (EVar "n"))
(DFunDef false "cellNumber" ((PCon "COr" (PVar "n") PWild)) (EVar "n"))
(DTypeSig false "cellsKey" (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyCon "String")))
(DFunDef false "cellsKey" ((PVar "cells")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "intToString") (EApp (EVar "cellNumber") (EVar "c"))))) (EVar "cells"))))
(DTypeSig false "litKey" (TyFun (TyCon "Lit") (TyCon "String")))
(DFunDef false "litKey" ((POr (PCon "LInt" (PVar "n")) (PCon "LByte" (PVar "n")))) (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LFloat" (PVar "f"))) (EIf (EBinOp "==" (EVar "f") (ELit (LFloat 0.0))) (ELit (LString "f0")) (EBinOp "++" (EBinOp "++" (ELit (LString "f")) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EVar "f")))) (ELit (LString "")))))
(DFunDef false "litKey" ((PCon "LString" (PVar "t"))) (EBinOp "++" (EBinOp "++" (ELit (LString "s")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LChar" (PVar "c"))) (EBinOp "++" (EBinOp "++" (ELit (LString "h")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LBool" (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LUnit")) (ELit (LString "u")))
(DFunDef false "litKey" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "l")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DData Private "Column" () ((variant "Column" (ConNamed (field "coHeads" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "coUsed" (TyCon "Int"))))) ())
(DData Private "Step" () ((variant "Drop" (ConPos)) (variant "OpenOnly" (ConPos)) (variant "Into" (ConPos (TyCon "Cell"))) (variant "Split" (ConPos (TyApp (TyCon "List") (TyCon "Cell"))))) ())
(DTypeSig false "decide" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyCon "Bool")))))
(DFunDef false "decide" ((PVar "s") (PVar "rows0") (PVar "query")) (EIf (EApp (EVar "searchSpent") (EVar "s")) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isNever")) (EVar "r"))))) (EVar "rows0"))) (DoLet false false (PVar "width") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "query")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "s") "seBudget")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "s") "seBudget")) (EBinOp "*" (EVar "width") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "rows"))))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "rows")) (EVar "True") (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "allList") (EVar "isAny"))) (EVar "rows")) (EVar "False") (EBlock (DoLet false false (PVar "steps") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "stepOf") (EVar "s"))) (EVar "query")) (EApp (EApp (EVar "columnsOf") (EVar "query")) (EVar "rows")))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isSplit")) (EVar "steps")) (EApp (EApp (EApp (EApp (EVar "splitOne") (EVar "s")) (EVar "rows")) (EVar "query")) (EVar "steps")) (EBlock (DoLet false false (PTuple (PVar "rows2") (PVar "query2")) (EApp (EApp (EApp (EApp (EVar "takeSteps") (EVar "s")) (EApp (EVar "firstInto") (EVar "steps"))) (EVar "rows")) (EVar "query"))) (DoExpr (EApp (EApp (EApp (EVar "decide") (EVar "s")) (EVar "rows2")) (EVar "query2"))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isNever" (TyFun (TyCon "Cell") (TyCon "Bool")))
(DFunDef false "isNever" ((PCon "CNever")) (EVar "True"))
(DFunDef false "isNever" (PWild) (EVar "False"))
(DTypeSig false "isSplit" (TyFun (TyCon "Step") (TyCon "Bool")))
(DFunDef false "isSplit" ((PCon "Split" PWild)) (EVar "True"))
(DFunDef false "isSplit" (PWild) (EVar "False"))
(DTypeSig false "columnsOf" (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyApp (TyCon "List") (TyCon "Column")))))
(DFunDef false "columnsOf" ((PVar "query") (PVar "rows")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "cols") (PVar "row")) (EApp (EApp (EApp (EVar "zipWith") (EVar "noteCell")) (EVar "cols")) (EVar "row")))) (EApp (EApp (EVar "map") (ELam (PWild) (ERecordCreate "Column" ((fa "coHeads" (EVar "omEmpty")) (fa "coUsed" (ELit (LInt 0))))))) (EVar "query"))) (EVar "rows")))
(DTypeSig false "noteCell" (TyFun (TyCon "Column") (TyFun (TyCon "Cell") (TyCon "Column"))))
(DFunDef false "noteCell" ((PVar "col") (PCon "CAny")) (EVar "col"))
(DFunDef false "noteCell" ((PVar "col") (PVar "cell")) (ERecordCreate "Column" ((fa "coHeads" (EApp (EApp (EVar "noteHead") (EVar "cell")) (EFieldAccess (EVar "col") "coHeads"))) (fa "coUsed" (EBinOp "+" (EFieldAccess (EVar "col") "coUsed") (ELit (LInt 1)))))))
(DTypeSig false "noteHead" (TyFun (TyCon "Cell") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "noteHead" ((PCon "CCon" PWild (PVar "c") PWild) (PVar "heads")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "heads")) (EVar "heads") (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EVar "heads"))))
(DFunDef false "noteHead" ((PCon "COr" PWild (PVar "alts")) (PVar "heads")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "noteHead") (EVar "a")) (EVar "acc")))) (EVar "heads")) (EVar "alts")))
(DFunDef false "noteHead" ((POr (PCon "CAny") (PCon "CNever") (PCon "CLit" PWild)) (PVar "heads")) (EVar "heads"))
(DTypeSig false "stepOf" (TyFun (TyCon "Search") (TyFun (TyCon "Cell") (TyFun (TyCon "Column") (TyCon "Step")))))
(DFunDef false "stepOf" ((PVar "s") (PVar "asked") (PVar "col")) (EIf (EBinOp "==" (EFieldAccess (EVar "col") "coUsed") (ELit (LInt 0))) (EVar "Drop") (EIf (EVar "otherwise") (EMatch (EVar "asked") (arm (POr (PCon "CCon" PWild PWild PWild) (PCon "CLit" PWild)) () (EApp (EVar "Into") (EVar "asked"))) (arm (PCon "COr" PWild (PVar "alts")) () (EApp (EVar "intoOrSplit") (EVar "alts"))) (arm (POr (PCon "CAny") (PCon "CNever")) () (EMatch (EApp (EApp (EVar "findMap") (EFieldAccess (EVar "s") "seSiblings")) (EApp (EVar "omKeys") (EFieldAccess (EVar "col") "coHeads"))) (arm (PCon "Some" (PVar "ctors")) ((GBool (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "col") "coHeads")))) (EVar "ctors")))) (EApp (EVar "intoOrSplit") (EApp (EApp (EVar "map") (EApp (EVar "openCon") (EVar "s"))) (EVar "ctors")))) (arm PWild () (EVar "OpenOnly"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "intoOrSplit" (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyCon "Step")))
(DFunDef false "intoOrSplit" ((PList (PVar "cell"))) (EApp (EVar "Into") (EVar "cell")))
(DFunDef false "intoOrSplit" ((PVar "cells")) (EApp (EVar "Split") (EVar "cells")))
(DTypeSig false "openCon" (TyFun (TyCon "Search") (TyFun (TyCon "String") (TyCon "Cell"))))
(DFunDef false "openCon" ((PVar "s") (PVar "c")) (EApp (EApp (EApp (EVar "CCon") (ELit (LInt 0))) (EVar "c")) (EApp (EApp (EVar "replicate") (EApp (EFieldAccess (EVar "s") "seArity") (EVar "c"))) (EVar "CAny"))))
(DTypeSig false "firstInto" (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyApp (TyCon "List") (TyCon "Step"))))
(DFunDef false "firstInto" ((PList)) (EListLit))
(DFunDef false "firstInto" ((PCons (PCon "Into" (PVar "c")) (PVar "rest"))) (ELetGroup ((lgb "later" (clause ((PCon "Into" PWild)) (EApp (EVar "Split") (EListLit))) (clause ((PVar "step")) (EVar "step")))) (EBinOp "::" (EApp (EVar "Into") (EVar "c")) (EApp (EApp (EVar "map") (EVar "later")) (EVar "rest")))))
(DFunDef false "firstInto" ((PCons (PVar "step") (PVar "rest"))) (EBinOp "::" (EVar "step") (EApp (EVar "firstInto") (EVar "rest"))))
(DTypeSig false "takeSteps" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyApp (TyCon "List") (TyCon "Cell"))))))))
(DFunDef false "takeSteps" (PWild (PVar "steps") (PVar "rows") (PVar "query")) (ETuple (EApp (EApp (EVar "flatMap") (EApp (EVar "rowAfter") (EVar "steps"))) (EVar "rows")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EApp (EApp (EVar "zipWith") (EVar "queryAfter")) (EVar "steps")) (EVar "query")))))
(DTypeSig false "queryAfter" (TyFun (TyCon "Step") (TyFun (TyCon "Cell") (TyApp (TyCon "List") (TyCon "Cell")))))
(DFunDef false "queryAfter" ((PCon "Drop") PWild) (EListLit))
(DFunDef false "queryAfter" ((PCon "OpenOnly") PWild) (EListLit))
(DFunDef false "queryAfter" ((PCon "Into" (PVar "cell")) PWild) (EApp (EVar "argsOf") (EVar "cell")))
(DFunDef false "queryAfter" ((PCon "Split" PWild) (PVar "asked")) (EListLit (EVar "asked")))
(DTypeSig false "argsOf" (TyFun (TyCon "Cell") (TyApp (TyCon "List") (TyCon "Cell"))))
(DFunDef false "argsOf" ((PCon "CCon" PWild PWild (PVar "args"))) (EVar "args"))
(DFunDef false "argsOf" (PWild) (EListLit))
(DTypeSig false "rowAfter" (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))))))
(DFunDef false "rowAfter" ((PCons (PVar "step") (PVar "steps")) (PCons (PVar "cell") (PVar "cells"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "rowAfter") (EVar "steps")) (EVar "cells"))) (DoExpr (EMatch (EVar "step") (arm (PCon "Drop") () (EVar "rest")) (arm (PCon "OpenOnly") () (EIf (EApp (EVar "isAny") (EVar "cell")) (EVar "rest") (EListLit))) (arm (PCon "Split" PWild) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "cell") (EVar "$sec$s")))) (EVar "rest"))) (arm (PCon "Into" (PVar "asked")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "args")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "args") (EVar "$sec$s")))) (EVar "rest")))) (EApp (EApp (EVar "matching") (EVar "asked")) (EVar "cell"))))))))
(DFunDef false "rowAfter" (PWild PWild) (EListLit (EListLit)))
(DTypeSig false "matching" (TyFun (TyCon "Cell") (TyFun (TyCon "Cell") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))))))
(DFunDef false "matching" ((PVar "asked") (PCon "CAny")) (EListLit (EApp (EApp (EVar "map") (ELam (PWild) (EVar "CAny"))) (EApp (EVar "argsOf") (EVar "asked")))))
(DFunDef false "matching" ((PCon "CCon" PWild (PVar "c") PWild) (PCon "CCon" PWild (PVar "d") (PVar "args"))) (EIf (EBinOp "==" (EVar "c") (EVar "d")) (EListLit (EVar "args")) (EListLit)))
(DFunDef false "matching" ((PCon "CLit" (PVar "n")) (PCon "CLit" (PVar "m"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EListLit (EListLit)) (EListLit)))
(DFunDef false "matching" ((PVar "asked") (PCon "COr" PWild (PVar "alts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "matching") (EVar "asked"))) (EVar "alts")))
(DFunDef false "matching" (PWild PWild) (EListLit))
(DTypeSig false "splitOne" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyCon "Bool"))))))
(DFunDef false "splitOne" ((PVar "s") (PVar "rows0") (PVar "query") (PVar "steps")) (EBlock (DoLet false false (PTuple (PVar "rows") (PVar "keys")) (EApp (EVar "distinctRows") (EVar "rows0"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "cellsKey") (EVar "query")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "|"))) (EApp (EVar "omKeys") (EVar "keys"))))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "HashMap.get") (EVar "key")) (EFieldAccess (EVar "s") "seKnown")) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "columnToSplit") (EVar "steps")) (EVar "rows"))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "decideAt") (EVar "s")) (EVar "rows")) (EVar "query")) (EVar "at")) (EVar "cell")))) (EApp (EApp (EVar "cellsAt") (EVar "at")) (EVar "steps")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "searchSpent") (EVar "s"))) (EApp (EApp (EApp (EVar "HashMap.insertInPlace") (EVar "key")) (EVar "answer")) (EFieldAccess (EVar "s") "seKnown")) (ELit LUnit))) (DoExpr (EVar "answer"))))))))
(DTypeSig false "distinctRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "distinctRows" ((PVar "rows")) (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "keys")) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "acc") (PVar "seen")) (PVar "row")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "cellsKey") (EVar "row"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (ETuple (EVar "acc") (EVar "seen")) (ETuple (EBinOp "::" (EVar "row") (EVar "acc")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen")))))))) (ETuple (EListLit) (EVar "omEmpty"))) (EVar "rows"))) (DoExpr (ETuple (EApp (EVar "reverseL") (EVar "kept")) (EVar "keys")))))
(DTypeSig false "decideAt" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyFun (TyCon "Int") (TyFun (TyCon "Cell") (TyCon "Bool")))))))
(DFunDef false "decideAt" ((PVar "s") (PVar "rows") (PVar "query") (PVar "at") (PVar "cell")) (EBlock (DoLet false false (PVar "steps") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (EVar "at")) (EApp (EVar "Into") (EVar "cell")) (EApp (EVar "Split") (EListLit))))) (ERangeList (ELit (LInt 0)) (EApp (EVar "listLen") (EVar "query")) false))) (DoLet false false (PTuple (PVar "rows2") (PVar "query2")) (EApp (EApp (EApp (EApp (EVar "takeSteps") (EVar "s")) (EVar "steps")) (EVar "rows")) (EVar "query"))) (DoExpr (EApp (EApp (EApp (EVar "decide") (EVar "s")) (EVar "rows2")) (EVar "query2")))))
(DTypeSig false "cellsAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyApp (TyCon "List") (TyCon "Cell")))))
(DFunDef false "cellsAt" (PWild (PList)) (EListLit))
(DFunDef false "cellsAt" ((PLit (LInt 0)) (PCons (PCon "Split" (PVar "cells")) PWild)) (EVar "cells"))
(DFunDef false "cellsAt" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "cellsAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "columnToSplit" (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyCon "Int"))))
(DFunDef false "columnToSplit" ((PVar "steps") (PVar "rows")) (EBlock (DoLet false true (PVar "conditions") (ELam ((PVar "row")) (EApp (EVar "listLen") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EVar "isAny") (EVar "c"))))) (EVar "row"))))) (DoLet false false (PVar "shortest") (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "best") (PVar "least")) (PVar "row")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "conditions") (EVar "row"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "least") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EVar "least"))) (ETuple (EVar "row") (EVar "n")) (ETuple (EVar "best") (EVar "least"))))))) (ETuple (EListLit) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (EVar "rows"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "narrowest") (ELit (LInt 0))) (EVar "steps")) (EApp (EVar "fst") (EVar "shortest"))) (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))))
(DTypeSig false "narrowest" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "narrowest" ((PVar "i") (PCons (PCon "Split" (PVar "cells")) (PVar "steps")) (PCons (PVar "cell") (PVar "row")) (PVar "best") (PVar "least")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isAny") (EVar "cell"))) (EBinOp "||" (EBinOp "<" (EVar "least") (ELit (LInt 0))) (EBinOp "<" (EApp (EVar "listLen") (EVar "cells")) (EVar "least")))) (EApp (EApp (EApp (EApp (EApp (EVar "narrowest") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "steps")) (EVar "row")) (EVar "i")) (EApp (EVar "listLen") (EVar "cells"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "narrowest") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "steps")) (EVar "row")) (EVar "best")) (EVar "least")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "narrowest" (PWild PWild PWild (PVar "best") PWild) (EVar "best"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true))))
(DUse false (UseAlias ("hash_map") "HashMap"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "replicate" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "isEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DData Private "Cell" () ((variant "CAny" (ConPos)) (variant "CNever" (ConPos)) (variant "CCon" (ConPos (TyCon "Int") (TyCon "String") (TyApp (TyCon "List") (TyCon "Cell")))) (variant "CLit" (ConPos (TyCon "Int"))) (variant "COr" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "Cell"))))) ())
(DData Abstract "Search" () ((variant "Search" (ConNamed (field "seArity" (TyFun (TyCon "String") (TyCon "Int"))) (field "seSiblings" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))) (field "seBudget" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "seNumbers" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int"))) (field "seKnown" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Bool")))))) ())
(DTypeSig true "newSearch" (TyFun (TyFun (TyCon "String") (TyCon "Int")) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Int") (TyCon "Search")))))
(DFunDef false "newSearch" ((PVar "arity") (PVar "siblings") (PVar "budget")) (ERecordCreate "Search" ((fa "seArity" (EVar "arity")) (fa "seSiblings" (EVar "siblings")) (fa "seBudget" (EApp (EVar "Ref") (EVar "budget"))) (fa "seNumbers" (EApp (EVar "HashMap.new") (ELit LUnit))) (fa "seKnown" (EApp (EVar "HashMap.new") (ELit LUnit))))))
(DTypeSig true "searchSpent" (TyFun (TyCon "Search") (TyCon "Bool")))
(DFunDef false "searchSpent" ((PVar "s")) (EBinOp "<=" (EUnOp "!" (EFieldAccess (EVar "s") "seBudget")) (ELit (LInt 0))))
(DTypeSig true "searchUseful" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))))
(DFunDef false "searchUseful" ((PVar "s") (PVar "rows") (PVar "query")) (EApp (EApp (EApp (EVar "decide") (EVar "s")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EApp (EVar "cellOf") (EVar "s")) (EVar "CNever")))) (EVar "rows"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "cellOf") (EVar "s")) (EVar "CAny"))) (EVar "query"))))
(DTypeSig false "cellOf" (TyFun (TyCon "Search") (TyFun (TyCon "Cell") (TyFun (TyCon "Pat") (TyCon "Cell")))))
(DFunDef false "cellOf" ((PVar "s") (PVar "range") (PCon "PCon" (PVar "c") PWild (PVar "args"))) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "cellOf") (EVar "s")) (EVar "range"))) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "CCon") (EApp (EApp (EVar "numberOf") (EVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "cellsKey") (EVar "cells")))) (ELit (LString ""))))) (EVar "c")) (EVar "cells")))))
(DFunDef false "cellOf" ((PVar "s") PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "CLit") (EApp (EApp (EVar "numberOf") (EVar "s")) (EApp (EVar "litKey") (EVar "l")))))
(DFunDef false "cellOf" ((PVar "s") (PVar "range") (PCon "POr" (PVar "alts"))) (EApp (EApp (EVar "orCell") (EVar "s")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "cellOf") (EVar "s")) (EVar "range"))) (EVar "alts"))))
(DFunDef false "cellOf" (PWild (PVar "range") (PCon "PRng" PWild PWild PWild)) (EVar "range"))
(DFunDef false "cellOf" (PWild PWild (POr (PCon "PWild") (PCon "PVar" PWild PWild PWild))) (EVar "CAny"))
(DFunDef false "cellOf" (PWild PWild (POr (PCon "PCons" PWild PWild) (PCon "PTuple" PWild) (PCon "PList" PWild) (PCon "PAs" PWild PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EApp (EVar "panic") (ELit (LString "internal error: a pattern of the match matrix is not canonical"))))
(DTypeSig false "orCell" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyCon "Cell"))))
(DFunDef false "orCell" ((PVar "s") (PVar "alts")) (EIf (EApp (EApp (EVar "anyList") (EVar "isAny")) (EVar "alts")) (EVar "CAny") (EMatch (EApp (EVar "alternatives") (EVar "alts")) (arm (PList) () (EVar "CNever")) (arm (PList (PVar "c")) () (EVar "c")) (arm (PVar "cells") () (EApp (EApp (EVar "COr") (EApp (EApp (EVar "numberOf") (EVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "o ")) (EApp (EVar "$core.display") (EApp (EVar "cellsKey") (EVar "cells")))) (ELit (LString ""))))) (EVar "cells"))))))
(DTypeSig false "isAny" (TyFun (TyCon "Cell") (TyCon "Bool")))
(DFunDef false "isAny" ((PCon "CAny")) (EVar "True"))
(DFunDef false "isAny" (PWild) (EVar "False"))
(DTypeSig false "alternatives" (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyApp (TyCon "List") (TyCon "Cell"))))
(DFunDef false "alternatives" ((PList)) (EListLit))
(DFunDef false "alternatives" ((PCons (PCon "CNever") (PVar "rest"))) (EApp (EVar "alternatives") (EVar "rest")))
(DFunDef false "alternatives" ((PCons (PCon "COr" PWild (PVar "inner")) (PVar "rest"))) (EBinOp "++" (EVar "inner") (EApp (EVar "alternatives") (EVar "rest"))))
(DFunDef false "alternatives" ((PCons (PVar "c") (PVar "rest"))) (EBinOp "::" (EVar "c") (EApp (EVar "alternatives") (EVar "rest"))))
(DTypeSig false "numberOf" (TyFun (TyCon "Search") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "numberOf" ((PVar "s") (PVar "key")) (EMatch (EApp (EApp (EVar "HashMap.get") (EVar "key")) (EFieldAccess (EVar "s") "seNumbers")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EBinOp "+" (EApp (EVar "HashMap.size") (EFieldAccess (EVar "s") "seNumbers")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EApp (EVar "HashMap.insertInPlace") (EVar "key")) (EVar "n")) (EFieldAccess (EVar "s") "seNumbers"))) (DoExpr (EVar "n"))))))
(DTypeSig false "cellNumber" (TyFun (TyCon "Cell") (TyCon "Int")))
(DFunDef false "cellNumber" ((PCon "CAny")) (ELit (LInt 0)))
(DFunDef false "cellNumber" ((PCon "CNever")) (ELit (LInt 1)))
(DFunDef false "cellNumber" ((PCon "CCon" (PVar "n") PWild PWild)) (EVar "n"))
(DFunDef false "cellNumber" ((PCon "CLit" (PVar "n"))) (EVar "n"))
(DFunDef false "cellNumber" ((PCon "COr" (PVar "n") PWild)) (EVar "n"))
(DTypeSig false "cellsKey" (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyCon "String")))
(DFunDef false "cellsKey" ((PVar "cells")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "intToString") (EApp (EVar "cellNumber") (EVar "c"))))) (EVar "cells"))))
(DTypeSig false "litKey" (TyFun (TyCon "Lit") (TyCon "String")))
(DFunDef false "litKey" ((POr (PCon "LInt" (PVar "n")) (PCon "LByte" (PVar "n")))) (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LFloat" (PVar "f"))) (EIf (EBinOp "==" (EVar "f") (ELit (LFloat 0.0))) (ELit (LString "f0")) (EBinOp "++" (EBinOp "++" (ELit (LString "f")) (EApp (EVar "$core.display") (EApp (EVar "floatToString") (EVar "f")))) (ELit (LString "")))))
(DFunDef false "litKey" ((PCon "LString" (PVar "t"))) (EBinOp "++" (EBinOp "++" (ELit (LString "s")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LChar" (PVar "c"))) (EBinOp "++" (EBinOp "++" (ELit (LString "h")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LBool" (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LUnit")) (ELit (LString "u")))
(DFunDef false "litKey" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "l")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DData Private "Column" () ((variant "Column" (ConNamed (field "coHeads" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "coUsed" (TyCon "Int"))))) ())
(DData Private "Step" () ((variant "Drop" (ConPos)) (variant "OpenOnly" (ConPos)) (variant "Into" (ConPos (TyCon "Cell"))) (variant "Split" (ConPos (TyApp (TyCon "List") (TyCon "Cell"))))) ())
(DTypeSig false "decide" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyCon "Bool")))))
(DFunDef false "decide" ((PVar "s") (PVar "rows0") (PVar "query")) (EIf (EApp (EVar "searchSpent") (EVar "s")) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isNever")) (EVar "r"))))) (EVar "rows0"))) (DoLet false false (PVar "width") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "query")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "s") "seBudget")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "s") "seBudget")) (EBinOp "*" (EVar "width") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EVar "rows"))))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "rows")) (EVar "True") (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "allList") (EVar "isAny"))) (EVar "rows")) (EVar "False") (EBlock (DoLet false false (PVar "steps") (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "stepOf") (EVar "s"))) (EVar "query")) (EApp (EApp (EVar "columnsOf") (EVar "query")) (EVar "rows")))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EVar "isSplit")) (EVar "steps")) (EApp (EApp (EApp (EApp (EVar "splitOne") (EVar "s")) (EVar "rows")) (EVar "query")) (EVar "steps")) (EBlock (DoLet false false (PTuple (PVar "rows2") (PVar "query2")) (EApp (EApp (EApp (EApp (EVar "takeSteps") (EVar "s")) (EApp (EVar "firstInto") (EVar "steps"))) (EVar "rows")) (EVar "query"))) (DoExpr (EApp (EApp (EApp (EVar "decide") (EVar "s")) (EVar "rows2")) (EVar "query2"))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isNever" (TyFun (TyCon "Cell") (TyCon "Bool")))
(DFunDef false "isNever" ((PCon "CNever")) (EVar "True"))
(DFunDef false "isNever" (PWild) (EVar "False"))
(DTypeSig false "isSplit" (TyFun (TyCon "Step") (TyCon "Bool")))
(DFunDef false "isSplit" ((PCon "Split" PWild)) (EVar "True"))
(DFunDef false "isSplit" (PWild) (EVar "False"))
(DTypeSig false "columnsOf" (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyApp (TyCon "List") (TyCon "Column")))))
(DFunDef false "columnsOf" ((PVar "query") (PVar "rows")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "cols") (PVar "row")) (EApp (EApp (EApp (EVar "zipWith") (EVar "noteCell")) (EVar "cols")) (EVar "row")))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ERecordCreate "Column" ((fa "coHeads" (EVar "omEmpty")) (fa "coUsed" (ELit (LInt 0))))))) (EVar "query"))) (EVar "rows")))
(DTypeSig false "noteCell" (TyFun (TyCon "Column") (TyFun (TyCon "Cell") (TyCon "Column"))))
(DFunDef false "noteCell" ((PVar "col") (PCon "CAny")) (EVar "col"))
(DFunDef false "noteCell" ((PVar "col") (PVar "cell")) (ERecordCreate "Column" ((fa "coHeads" (EApp (EApp (EVar "noteHead") (EVar "cell")) (EFieldAccess (EVar "col") "coHeads"))) (fa "coUsed" (EBinOp "+" (EFieldAccess (EVar "col") "coUsed") (ELit (LInt 1)))))))
(DTypeSig false "noteHead" (TyFun (TyCon "Cell") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "noteHead" ((PCon "CCon" PWild (PVar "c") PWild) (PVar "heads")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "heads")) (EVar "heads") (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EVar "heads"))))
(DFunDef false "noteHead" ((PCon "COr" PWild (PVar "alts")) (PVar "heads")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "a")) (EApp (EApp (EVar "noteHead") (EVar "a")) (EVar "acc")))) (EVar "heads")) (EVar "alts")))
(DFunDef false "noteHead" ((POr (PCon "CAny") (PCon "CNever") (PCon "CLit" PWild)) (PVar "heads")) (EVar "heads"))
(DTypeSig false "stepOf" (TyFun (TyCon "Search") (TyFun (TyCon "Cell") (TyFun (TyCon "Column") (TyCon "Step")))))
(DFunDef false "stepOf" ((PVar "s") (PVar "asked") (PVar "col")) (EIf (EBinOp "==" (EFieldAccess (EVar "col") "coUsed") (ELit (LInt 0))) (EVar "Drop") (EIf (EVar "otherwise") (EMatch (EVar "asked") (arm (POr (PCon "CCon" PWild PWild PWild) (PCon "CLit" PWild)) () (EApp (EVar "Into") (EVar "asked"))) (arm (PCon "COr" PWild (PVar "alts")) () (EApp (EVar "intoOrSplit") (EVar "alts"))) (arm (POr (PCon "CAny") (PCon "CNever")) () (EMatch (EApp (EApp (EVar "findMap") (EFieldAccess (EVar "s") "seSiblings")) (EApp (EVar "omKeys") (EFieldAccess (EVar "col") "coHeads"))) (arm (PCon "Some" (PVar "ctors")) ((GBool (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "col") "coHeads")))) (EVar "ctors")))) (EApp (EVar "intoOrSplit") (EApp (EApp (EMethodRef "map") (EApp (EVar "openCon") (EVar "s"))) (EVar "ctors")))) (arm PWild () (EVar "OpenOnly"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "intoOrSplit" (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyCon "Step")))
(DFunDef false "intoOrSplit" ((PList (PVar "cell"))) (EApp (EVar "Into") (EVar "cell")))
(DFunDef false "intoOrSplit" ((PVar "cells")) (EApp (EVar "Split") (EVar "cells")))
(DTypeSig false "openCon" (TyFun (TyCon "Search") (TyFun (TyCon "String") (TyCon "Cell"))))
(DFunDef false "openCon" ((PVar "s") (PVar "c")) (EApp (EApp (EApp (EVar "CCon") (ELit (LInt 0))) (EVar "c")) (EApp (EApp (EVar "replicate") (EApp (EFieldAccess (EVar "s") "seArity") (EVar "c"))) (EVar "CAny"))))
(DTypeSig false "firstInto" (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyApp (TyCon "List") (TyCon "Step"))))
(DFunDef false "firstInto" ((PList)) (EListLit))
(DFunDef false "firstInto" ((PCons (PCon "Into" (PVar "c")) (PVar "rest"))) (ELetGroup ((lgb "later" (clause ((PCon "Into" PWild)) (EApp (EVar "Split") (EListLit))) (clause ((PVar "step")) (EVar "step")))) (EBinOp "::" (EApp (EVar "Into") (EVar "c")) (EApp (EApp (EMethodRef "map") (EVar "later")) (EVar "rest")))))
(DFunDef false "firstInto" ((PCons (PVar "step") (PVar "rest"))) (EBinOp "::" (EVar "step") (EApp (EVar "firstInto") (EVar "rest"))))
(DTypeSig false "takeSteps" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyApp (TyCon "List") (TyCon "Cell"))))))))
(DFunDef false "takeSteps" (PWild (PVar "steps") (PVar "rows") (PVar "query")) (ETuple (EApp (EApp (EDictApp "flatMap") (EApp (EVar "rowAfter") (EVar "steps"))) (EVar "rows")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EApp (EApp (EVar "zipWith") (EVar "queryAfter")) (EVar "steps")) (EVar "query")))))
(DTypeSig false "queryAfter" (TyFun (TyCon "Step") (TyFun (TyCon "Cell") (TyApp (TyCon "List") (TyCon "Cell")))))
(DFunDef false "queryAfter" ((PCon "Drop") PWild) (EListLit))
(DFunDef false "queryAfter" ((PCon "OpenOnly") PWild) (EListLit))
(DFunDef false "queryAfter" ((PCon "Into" (PVar "cell")) PWild) (EApp (EVar "argsOf") (EVar "cell")))
(DFunDef false "queryAfter" ((PCon "Split" PWild) (PVar "asked")) (EListLit (EVar "asked")))
(DTypeSig false "argsOf" (TyFun (TyCon "Cell") (TyApp (TyCon "List") (TyCon "Cell"))))
(DFunDef false "argsOf" ((PCon "CCon" PWild PWild (PVar "args"))) (EVar "args"))
(DFunDef false "argsOf" (PWild) (EListLit))
(DTypeSig false "rowAfter" (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))))))
(DFunDef false "rowAfter" ((PCons (PVar "step") (PVar "steps")) (PCons (PVar "cell") (PVar "cells"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EVar "rowAfter") (EVar "steps")) (EVar "cells"))) (DoExpr (EMatch (EVar "step") (arm (PCon "Drop") () (EVar "rest")) (arm (PCon "OpenOnly") () (EIf (EApp (EVar "isAny") (EVar "cell")) (EVar "rest") (EListLit))) (arm (PCon "Split" PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "cell") (EVar "$sec$s")))) (EVar "rest"))) (arm (PCon "Into" (PVar "asked")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "args") (EVar "$sec$s")))) (EVar "rest")))) (EApp (EApp (EVar "matching") (EVar "asked")) (EVar "cell"))))))))
(DFunDef false "rowAfter" (PWild PWild) (EListLit (EListLit)))
(DTypeSig false "matching" (TyFun (TyCon "Cell") (TyFun (TyCon "Cell") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))))))
(DFunDef false "matching" ((PVar "asked") (PCon "CAny")) (EListLit (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "CAny"))) (EApp (EVar "argsOf") (EVar "asked")))))
(DFunDef false "matching" ((PCon "CCon" PWild (PVar "c") PWild) (PCon "CCon" PWild (PVar "d") (PVar "args"))) (EIf (EBinOp "==" (EVar "c") (EVar "d")) (EListLit (EVar "args")) (EListLit)))
(DFunDef false "matching" ((PCon "CLit" (PVar "n")) (PCon "CLit" (PVar "m"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EListLit (EListLit)) (EListLit)))
(DFunDef false "matching" ((PVar "asked") (PCon "COr" PWild (PVar "alts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matching") (EVar "asked"))) (EVar "alts")))
(DFunDef false "matching" (PWild PWild) (EListLit))
(DTypeSig false "splitOne" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyCon "Bool"))))))
(DFunDef false "splitOne" ((PVar "s") (PVar "rows0") (PVar "query") (PVar "steps")) (EBlock (DoLet false false (PTuple (PVar "rows") (PVar "keys")) (EApp (EVar "distinctRows") (EVar "rows0"))) (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "cellsKey") (EVar "query")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "|"))) (EApp (EVar "omKeys") (EVar "keys"))))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "HashMap.get") (EVar "key")) (EFieldAccess (EVar "s") "seKnown")) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "columnToSplit") (EVar "steps")) (EVar "rows"))) (DoLet false false (PVar "answer") (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "decideAt") (EVar "s")) (EVar "rows")) (EVar "query")) (EVar "at")) (EVar "cell")))) (EApp (EApp (EVar "cellsAt") (EVar "at")) (EVar "steps")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "searchSpent") (EVar "s"))) (EApp (EApp (EApp (EVar "HashMap.insertInPlace") (EVar "key")) (EVar "answer")) (EFieldAccess (EVar "s") "seKnown")) (ELit LUnit))) (DoExpr (EVar "answer"))))))))
(DTypeSig false "distinctRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "distinctRows" ((PVar "rows")) (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "keys")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "acc") (PVar "seen")) (PVar "row")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "cellsKey") (EVar "row"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "seen")) (ETuple (EVar "acc") (EVar "seen")) (ETuple (EBinOp "::" (EVar "row") (EVar "acc")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "seen")))))))) (ETuple (EListLit) (EVar "omEmpty"))) (EVar "rows"))) (DoExpr (ETuple (EApp (EVar "reverseL") (EVar "kept")) (EVar "keys")))))
(DTypeSig false "decideAt" (TyFun (TyCon "Search") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyFun (TyCon "Int") (TyFun (TyCon "Cell") (TyCon "Bool")))))))
(DFunDef false "decideAt" ((PVar "s") (PVar "rows") (PVar "query") (PVar "at") (PVar "cell")) (EBlock (DoLet false false (PVar "steps") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (EVar "at")) (EApp (EVar "Into") (EVar "cell")) (EApp (EVar "Split") (EListLit))))) (ERangeList (ELit (LInt 0)) (EApp (EVar "listLen") (EVar "query")) false))) (DoLet false false (PTuple (PVar "rows2") (PVar "query2")) (EApp (EApp (EApp (EApp (EVar "takeSteps") (EVar "s")) (EVar "steps")) (EVar "rows")) (EVar "query"))) (DoExpr (EApp (EApp (EApp (EVar "decide") (EVar "s")) (EVar "rows2")) (EVar "query2")))))
(DTypeSig false "cellsAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyApp (TyCon "List") (TyCon "Cell")))))
(DFunDef false "cellsAt" (PWild (PList)) (EListLit))
(DFunDef false "cellsAt" ((PLit (LInt 0)) (PCons (PCon "Split" (PVar "cells")) PWild)) (EVar "cells"))
(DFunDef false "cellsAt" ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "cellsAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "columnToSplit" (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Cell"))) (TyCon "Int"))))
(DFunDef false "columnToSplit" ((PVar "steps") (PVar "rows")) (EBlock (DoLet false true (PVar "conditions") (ELam ((PVar "row")) (EApp (EVar "listLen") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EVar "isAny") (EVar "c"))))) (EVar "row"))))) (DoLet false false (PVar "shortest") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "best") (PVar "least")) (PVar "row")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "conditions") (EVar "row"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "least") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EVar "least"))) (ETuple (EVar "row") (EVar "n")) (ETuple (EVar "best") (EVar "least"))))))) (ETuple (EListLit) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (EVar "rows"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "narrowest") (ELit (LInt 0))) (EVar "steps")) (EApp (EVar "fst") (EVar "shortest"))) (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))))
(DTypeSig false "narrowest" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Step")) (TyFun (TyApp (TyCon "List") (TyCon "Cell")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "narrowest" ((PVar "i") (PCons (PCon "Split" (PVar "cells")) (PVar "steps")) (PCons (PVar "cell") (PVar "row")) (PVar "best") (PVar "least")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isAny") (EVar "cell"))) (EBinOp "||" (EBinOp "<" (EVar "least") (ELit (LInt 0))) (EBinOp "<" (EApp (EVar "listLen") (EVar "cells")) (EVar "least")))) (EApp (EApp (EApp (EApp (EApp (EVar "narrowest") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "steps")) (EVar "row")) (EVar "i")) (EApp (EVar "listLen") (EVar "cells"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "narrowest") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "steps")) (EVar "row")) (EVar "best")) (EVar "least")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "narrowest" (PWild PWild PWild (PVar "best") PWild) (EVar "best"))
