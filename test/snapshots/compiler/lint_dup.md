# META
source_lines=301
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lint_dup.mdk — the duplicate-body occurrence engine: per-clause
-- facts, occurrence grouping and the cross-file join.  The runner (`lint_walk`),
-- the `lint` facade and the cross-file rule all use it, so it sits below them.

import frontend.ast.{Loc(..), Pat(..), FieldAssign(..), Expr(..), Decl(..)}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.util.{
  listLen, allList, filterList, reverseL, joinWith, sortUniqS
}
import hash_map.{HashMap, new, insertInPlace, has, getOr, keys}
import list.{reverse, sortOn}
import ir.sexp.{exprSexp, patSexp}
import tools.lint_core.{DupClause(..), Finding(..), noFix}
import tools.lint_shared.{lineLoc, isCtorName, ruleNameDuplicateBody, unwrapLoc}

-- minimum body complexity (count of AST nodes) to be eligible.  Calibrated so the
-- real stdlib/compiler libraries stay quiet absent genuine duplication.
dupComplexityThreshold : Int
dupComplexityThreshold = 10

-- The text two equal clauses share: the parameter patterns, then the body's dump.
export
clauseKey : List Pat -> String -> String
clauseKey pats body = "\{joinWith "|" (map patSexp pats)} => \{body}"

-- How many nodes a dump holds: each node opens one '('.
export
nodeCount : String -> Int
nodeCount dump =
  let cs = stringToChars dump
  countOpenParens cs (arrayLength cs) 0 0

countOpenParens : Array Char -> Int -> Int -> Int -> Int
countOpenParens cs n i0 acc0 = go i0 acc0
  where
    go i acc
      | i >= n = acc
      | arrayGetUnsafe i cs == '(' = go (i + 1) (acc + 1)
      | otherwise = go (i + 1) acc

-- A body built ENTIRELY out of literals, variable references, tuples/lists/
-- records/maps/sets of those, and data-CONSTRUCTOR application (an `EApp` whose
-- ultimate head is an upper-case `EVar` — Medaka's ctor-naming convention) is
-- DATA, not logic: it calls no function, branches on nothing.  Two files that
-- coincidentally wire up parallel fixture literals with the same shape (e.g. a
-- `specs : List (String, String, Option Int, List (List Cell))` table built from
-- differently-named-but-identically-shaped rows) are not a copy-paste hazard —
-- there is no *behavior* to diverge, only data, and the fields plainly differ
-- file-to-file even when the structural skeleton matches.  A body containing
-- ANY call to a lower-case function (a real combinator, a `println`, string
-- interpolation invoking a formatter, …) or any control flow (`if`/`match`/
-- `do`) is NOT pure data and remains fully eligible — that is where actual
-- logic can silently diverge, which is the defect this rule exists to catch.
export
isPureDataExpr : Expr -> Bool
isPureDataExpr e =
  let e2 = unwrapLoc e
  match e2
    ELit _ => True
    ENumLit _ _ _ => True
    EWideLit _ _ _ _ => True
    EVar _ => True
    ETuple es => allList isPureDataExpr es
    EListLit es => allList isPureDataExpr es
    EArrayLit es => allList isPureDataExpr es
    ERecordCreate _ _ fields => allList isPureDataField fields
    EMapLit _ kvs => allList isPureDataKv kvs
    ESetLit _ es => allList isPureDataExpr es
    EAnnot inner _ => isPureDataExpr inner
    EUnOp _ inner _ => isPureDataExpr inner
    EApp _ _ if appHeadIsCtor e2 => allList isPureDataExpr (appArgs e2)
    ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ELoc _ _ | EDoOrigin _ _ | EApp _ _ =>
      False

isPureDataField : FieldAssign -> Bool
isPureDataField (FieldAssign _ e) = isPureDataExpr e

isPureDataKv : (Expr, Expr) -> Bool
isPureDataKv (k, v) = isPureDataExpr k && isPureDataExpr v

-- the ultimate callee of an `EApp` spine is an upper-case `EVar` (a data ctor,
-- by Medaka's naming convention — see `isCtorName`), not an ordinary function.
appHeadIsCtor : Expr -> Bool
appHeadIsCtor e = match unwrapLoc e
  EVar name => isCtorName name
  EApp f _ => appHeadIsCtor f
  _ => False

-- an `EApp` spine's arguments, left-to-right (innermost-first application
-- unwound into a flat list).
appArgs : Expr -> List Expr
appArgs e = reverseL (appArgsRev e)

appArgsRev : Expr -> List Expr
appArgsRev e = match unwrapLoc e
  EApp f a => a :: appArgsRev f
  _ => []

-- One occurrence of a body: where the finding would stand, the function's name and
-- the key that equal bodies share.
public export data DupOcc = DupOcc {
  occFile : String,
  occLine : Int,
  occName : String,
  occKey : String,
}

-- The join: the occurrences of every file to findings.  A cached run reaches it with
-- the occurrences it read back and a fresh run with those it computed, so both
-- report the same.  The occurrences are what may be stored, never the findings: a
-- finding names file A because of file B, and a stored one would outlive an edit to
-- B that retracts it.
export
dupJoin : List DupOcc -> List Finding
dupJoin occs =
  bucketsWhere (occ => occ.occKey) spansFiles occs
    |> flatMap emitDupGroup
    |> dedupeFindings

-- The items by key, each bucket in the items' order: the buckets `wanted` holds of,
-- in key order.  One pass fills the buckets and only the keys of the wanted ones are
-- sorted, since a scan of all items for each key is quadratic in the size of the tree.
export
bucketsWhere : (a -> String) -> (List a -> Bool) -> List a -> List (List a)
bucketsWhere keyOf wanted items =
  let buckets = new ()
  each
    (item =>
      let key = keyOf item
      insertInPlace key (item :: getOr [] key buckets) buckets)
    items
  keys buckets
    |> filter (key => wanted (getOr [] key buckets))
    |> sortUniqS
    |> map (key => reverse (getOr [] key buckets))

-- Both occurrence grains can key the SAME duplicate pair: a multi-clause
-- function whose every clause matches another's fires once per matching clause
-- and once in aggregate, and the aggregate anchors at the first individually
-- eligible clause — the very line the clause grain reports.  The two findings
-- are then word-for-word identical, and a reader gains nothing from reading the
-- sentence twice.
--
-- Repeats are dropped HERE rather than prevented at the occurrence level because
-- only the rendered finding can tell whether two grains say the same thing: the
-- grains carry different keys, so they group over different partner-file sets,
-- and a clause grain that spans strictly more files than the aggregate says
-- something the aggregate does not.  First finding wins, so the `sortUniqS`-
-- ordered output above keeps its order.
dedupeFindings : List Finding -> List Finding
dedupeFindings fs =
  let seen = new ()
  dedupeFindingsGo seen fs

dedupeFindingsGo : HashMap String Unit -> List Finding -> List Finding
dedupeFindingsGo _ [] = []
dedupeFindingsGo seen (f :: rest)
  | has (findingDedupeKey f) seen = dedupeFindingsGo seen rest
  | otherwise =
    insertInPlace (findingDedupeKey f) () seen
    f :: dedupeFindingsGo seen rest

findingDedupeKey : Finding -> String
findingDedupeKey f = "\{f.rule}\n\{dupLocKey f.loc}\n\{f.message}"

dupLocKey : Option Loc -> String
dupLocKey (Some (Loc file line col _ _)) = "\{file}:\{line}:\{col}"
dupLocKey None = "-"

-- A group can report when its occurrences are in two files or more.
spansFiles : List DupOcc -> Bool
spansFiles occs = listLen (distinctFiles occs) >= 2

distinctFiles : List DupOcc -> List String
distinctFiles occs = sortUniqS (map (occ => occ.occFile) occs)

-- One occurrence per eligible top-level clause, plus one per eligible function of
-- several clauses.
export
dupOccsOfClauses : String -> List DupClause -> List DupOcc
dupOccsOfClauses path clauses =
  flatMap (dupOccsOfGroup path) (dupClauseGroups clauses)

export
dupClauseOfDecl : (Decl, Option Loc) -> List DupClause
dupClauseOfDecl (d, loc) = match d
  DFunDef _ name pats body _ _ =>
    let dump = exprSexp body
    [
      DupClause {
        dcName = name,
        dcLine = locLineOf loc,
        dcKey = clauseKey pats dump,
        dcCost = nodeCount dump,
        dcPure = isPureDataExpr body,
      },
    ]
  DAttrib _ inner => dupClauseOfDecl (inner, loc)
  DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DProp _ _ _ _ _ | DTest _ _ _ _ | DInterface {} | DImpl {} | DTypeAlias {} | DNewtype {} | DLetGroup _ _ =>
    []

-- Clauses of one function are adjacent in the decl list, so consecutive runs of
-- a name group them.  Grouping by name across the whole file instead would fuse
-- two unrelated definitions if a file ever held one name twice.
dupClauseGroups : List DupClause -> List (List DupClause)
dupClauseGroups [] = []
dupClauseGroups (c :: rest) =
  let (same, others) = dupSpanName c.dcName rest
  (c :: same) :: dupClauseGroups others

dupSpanName : String -> List DupClause -> (List DupClause, List DupClause)
dupSpanName _ [] = ([], [])
dupSpanName nm (c :: rest)
  | c.dcName == nm =
    let (same, others) = dupSpanName nm rest
    (c :: same, others)
  | otherwise = ([], c :: rest)

dupOccsOfGroup : String -> List DupClause -> List DupOcc
dupOccsOfGroup path cs = dupClauseOccs path cs ++ dupAggregateOcc path cs

-- Clause grain: each clause that clears the floor on its own, keyed and reported
-- at its own line.
dupClauseOccs : String -> List DupClause -> List DupOcc
dupClauseOccs path cs = map (clauseOcc path) (filterList reportsAlone cs)

reportsAlone : DupClause -> Bool
reportsAlone c = c.dcCost >= dupComplexityThreshold && not c.dcPure

clauseOcc : String -> DupClause -> DupOcc
clauseOcc path c = DupOcc {
  occFile = path,
  occLine = c.dcLine,
  occName = c.dcName,
  occKey = c.dcKey,
}

-- Function grain.  The group is eligible when the COMBINED body clears the floor
-- and at least one clause is real logic: a function all of whose clauses are
-- pure data is data.  A one-clause group has nothing to aggregate — its function
-- grain is byte-for-byte its clause grain — so it yields nothing here.
dupAggregateOcc : String -> List DupClause -> List DupOcc
dupAggregateOcc _ [] = []
dupAggregateOcc _ [_] = []
dupAggregateOcc path (c :: cs)
  | dupGroupCost (c :: cs) >= dupComplexityThreshold
    && not (allList dcPureOf (c :: cs)) = [
    DupOcc {
      occFile = path,
      occLine = dupAnchorLine (c :: cs) c.dcLine,
      occName = c.dcName,
      occKey = joinWith "\n" (map dcKeyOf (c :: cs)),
    },
  ]
  | otherwise = []

-- WHERE the finding points, and this is load-bearing rather than cosmetic.
-- A suppression directive is matched against the reported line, so moving an
-- anchor silently un-suppresses a duplicate someone has already adjudicated —
-- and this tree carries over a hundred such directives.  So the anchor is the
-- first clause that clears the floor on its own, which is exactly the clause the
-- per-clause rule reports and therefore exactly the clause every existing
-- directive was placed above.  Aggregation then only ADDS findings; it moves
-- none.  A function that fires only in aggregate has no such clause and no
-- directive to preserve, so it anchors at its first clause, where a reader looks
-- to find the function.
dupAnchorLine : List DupClause -> Int -> Int
dupAnchorLine cs fallback =
  option fallback (c => c.dcLine) (find reportsAlone cs)

dcKeyOf : DupClause -> String
dcKeyOf c = c.dcKey

dcPureOf : DupClause -> Bool
dcPureOf c = c.dcPure

dupGroupCost : List DupClause -> Int
dupGroupCost cs = sum (map (c => c.dcCost) cs)

locLineOf : Option Loc -> Int
locLineOf (Some (Loc _ l _ _ _)) = l
locLineOf None = 1

-- The findings of one group of equal bodies that spans two files or more.
emitDupGroup : List DupOcc -> List Finding
emitDupGroup occs =
  let files = distinctFiles occs
  map (dupFinding files) (sortOn (occ => (occ.occFile, occ.occLine)) occs)

dupFinding : List String -> DupOcc -> Finding
dupFinding files (DupOcc { occFile, occLine, occName, ... }) =
  let others = filterList (/= occFile) files
  Finding {
    rule = ruleNameDuplicateBody,
    message =
      "function '\{occName}' has a body structurally identical to a definition in \{joinWith ", " others} — consolidate into a shared module",
    severity = SevWarning,
    loc = Some (lineLoc occFile occLine),
    fix = noFix,
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Pat" true) (mem "FieldAssign" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "filterList" false) (mem "reverseL" false) (mem "joinWith" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false) (mem "keys" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sortOn" false))))
(DUse false (UseGroup ("ir" "sexp") ((mem "exprSexp" false) (mem "patSexp" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "DupClause" true) (mem "Finding" true) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "lineLoc" false) (mem "isCtorName" false) (mem "ruleNameDuplicateBody" false) (mem "unwrapLoc" false))))
(DTypeSig false "dupComplexityThreshold" (TyCon "Int"))
(DFunDef false "dupComplexityThreshold" () (ELit (LInt 10)))
(DTypeSig true "clauseKey" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "clauseKey" ((PVar "pats") (PVar "body")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "|"))) (EApp (EApp (EVar "map") (EVar "patSexp")) (EVar "pats"))))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))
(DTypeSig true "nodeCount" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "nodeCount" ((PVar "dump")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "dump"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "countOpenParens") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))) (ELit (LInt 0))))))
(DTypeSig false "countOpenParens" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "countOpenParens" ((PVar "cs") (PVar "n") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "isPureDataExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isPureDataExpr" ((PVar "e")) (EBlock (DoLet false false (PVar "e2") (EApp (EVar "unwrapLoc") (EVar "e"))) (DoExpr (EMatch (EVar "e2") (arm (PCon "ELit" PWild) () (EVar "True")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EWideLit" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm (PCon "ETuple" (PVar "es")) () (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EVar "es"))) (arm (PCon "EListLit" (PVar "es")) () (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EVar "es"))) (arm (PCon "EArrayLit" (PVar "es")) () (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EVar "es"))) (arm (PCon "ERecordCreate" PWild PWild (PVar "fields")) () (EApp (EApp (EVar "allList") (EVar "isPureDataField")) (EVar "fields"))) (arm (PCon "EMapLit" PWild (PVar "kvs")) () (EApp (EApp (EVar "allList") (EVar "isPureDataKv")) (EVar "kvs"))) (arm (PCon "ESetLit" PWild (PVar "es")) () (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EVar "es"))) (arm (PCon "EAnnot" (PVar "inner") PWild) () (EApp (EVar "isPureDataExpr") (EVar "inner"))) (arm (PCon "EUnOp" PWild (PVar "inner") PWild) () (EApp (EVar "isPureDataExpr") (EVar "inner"))) (arm (PCon "EApp" PWild PWild) ((GBool (EApp (EVar "appHeadIsCtor") (EVar "e2")))) (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EApp (EVar "appArgs") (EVar "e2")))) (arm (POr (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "EApp" PWild PWild)) () (EVar "False"))))))
(DTypeSig false "isPureDataField" (TyFun (TyCon "FieldAssign") (TyCon "Bool")))
(DFunDef false "isPureDataField" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "isPureDataExpr") (EVar "e")))
(DTypeSig false "isPureDataKv" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "isPureDataKv" ((PTuple (PVar "k") (PVar "v"))) (EBinOp "&&" (EApp (EVar "isPureDataExpr") (EVar "k")) (EApp (EVar "isPureDataExpr") (EVar "v"))))
(DTypeSig false "appHeadIsCtor" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "appHeadIsCtor" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "name")) () (EApp (EVar "isCtorName") (EVar "name"))) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EVar "appHeadIsCtor") (EVar "f"))) (arm PWild () (EVar "False"))))
(DTypeSig false "appArgs" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "appArgs" ((PVar "e")) (EApp (EVar "reverseL") (EApp (EVar "appArgsRev") (EVar "e"))))
(DTypeSig false "appArgsRev" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "appArgsRev" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "a")) () (EBinOp "::" (EVar "a") (EApp (EVar "appArgsRev") (EVar "f")))) (arm PWild () (EListLit))))
(DData Public "DupOcc" () ((variant "DupOcc" (ConNamed (field "occFile" (TyCon "String")) (field "occLine" (TyCon "Int")) (field "occName" (TyCon "String")) (field "occKey" (TyCon "String"))))) ())
(DTypeSig true "dupJoin" (TyFun (TyApp (TyCon "List") (TyCon "DupOcc")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "dupJoin" ((PVar "occs")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "bucketsWhere") (ELam ((PVar "occ")) (EFieldAccess (EVar "occ") "occKey"))) (EVar "spansFiles")) (EVar "occs")) (EApp (EVar "flatMap") (EVar "emitDupGroup"))) (EVar "dedupeFindings")))
(DTypeSig true "bucketsWhere" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "bucketsWhere" ((PVar "keyOf") (PVar "wanted") (PVar "items")) (EBlock (DoLet false false (PVar "buckets") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "item")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "keyOf") (EVar "item"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "::" (EVar "item") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "buckets")))) (EVar "buckets")))))) (EVar "items"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "keys") (EVar "buckets")) (EApp (EVar "filter") (ELam ((PVar "key")) (EApp (EVar "wanted") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "buckets")))))) (EVar "sortUniqS")) (EApp (EVar "map") (ELam ((PVar "key")) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "buckets")))))))))
(DTypeSig false "dedupeFindings" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "dedupeFindings" ((PVar "fs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "dedupeFindingsGo") (EVar "seen")) (EVar "fs")))))
(DTypeSig false "dedupeFindingsGo" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "dedupeFindingsGo" (PWild (PList)) (EListLit))
(DFunDef false "dedupeFindingsGo" ((PVar "seen") (PCons (PVar "f") (PVar "rest"))) (EIf (EApp (EApp (EVar "has") (EApp (EVar "findingDedupeKey") (EVar "f"))) (EVar "seen")) (EApp (EApp (EVar "dedupeFindingsGo") (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "findingDedupeKey") (EVar "f"))) (ELit LUnit)) (EVar "seen"))) (DoExpr (EBinOp "::" (EVar "f") (EApp (EApp (EVar "dedupeFindingsGo") (EVar "seen")) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "findingDedupeKey" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "findingDedupeKey" ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "rule"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "dupLocKey") (EFieldAccess (EVar "f") "loc")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "message"))) (ELit (LString ""))))
(DTypeSig false "dupLocKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "dupLocKey" ((PCon "Some" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))))
(DFunDef false "dupLocKey" ((PCon "None")) (ELit (LString "-")))
(DTypeSig false "spansFiles" (TyFun (TyApp (TyCon "List") (TyCon "DupOcc")) (TyCon "Bool")))
(DFunDef false "spansFiles" ((PVar "occs")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EVar "distinctFiles") (EVar "occs"))) (ELit (LInt 2))))
(DTypeSig false "distinctFiles" (TyFun (TyApp (TyCon "List") (TyCon "DupOcc")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "distinctFiles" ((PVar "occs")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (ELam ((PVar "occ")) (EFieldAccess (EVar "occ") "occFile"))) (EVar "occs"))))
(DTypeSig true "dupOccsOfClauses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupOcc")))))
(DFunDef false "dupOccsOfClauses" ((PVar "path") (PVar "clauses")) (EApp (EApp (EVar "flatMap") (EApp (EVar "dupOccsOfGroup") (EVar "path"))) (EApp (EVar "dupClauseGroups") (EVar "clauses"))))
(DTypeSig true "dupClauseOfDecl" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DupClause"))))
(DFunDef false "dupClauseOfDecl" ((PTuple (PVar "d") (PVar "loc"))) (EMatch (EVar "d") (arm (PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") PWild PWild) () (EBlock (DoLet false false (PVar "dump") (EApp (EVar "exprSexp") (EVar "body"))) (DoExpr (EListLit (ERecordCreate "DupClause" ((fa "dcName" (EVar "name")) (fa "dcLine" (EApp (EVar "locLineOf") (EVar "loc"))) (fa "dcKey" (EApp (EApp (EVar "clauseKey") (EVar "pats")) (EVar "dump"))) (fa "dcCost" (EApp (EVar "nodeCount") (EVar "dump"))) (fa "dcPure" (EApp (EVar "isPureDataExpr") (EVar "body"))))))))) (arm (PCon "DAttrib" PWild (PVar "inner")) () (EApp (EVar "dupClauseOfDecl") (ETuple (EVar "inner") (EVar "loc")))) (arm (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild)) () (EListLit))))
(DTypeSig false "dupClauseGroups" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "DupClause")))))
(DFunDef false "dupClauseGroups" ((PList)) (EListLit))
(DFunDef false "dupClauseGroups" ((PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "same") (PVar "others")) (EApp (EApp (EVar "dupSpanName") (EFieldAccess (EVar "c") "dcName")) (EVar "rest"))) (DoExpr (EBinOp "::" (EBinOp "::" (EVar "c") (EVar "same")) (EApp (EVar "dupClauseGroups") (EVar "others"))))))
(DTypeSig false "dupSpanName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyTuple (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupClause"))))))
(DFunDef false "dupSpanName" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "dupSpanName" ((PVar "nm") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "dcName") (EVar "nm")) (EBlock (DoLet false false (PTuple (PVar "same") (PVar "others")) (EApp (EApp (EVar "dupSpanName") (EVar "nm")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "same")) (EVar "others")))) (EIf (EVar "otherwise") (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dupOccsOfGroup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupOcc")))))
(DFunDef false "dupOccsOfGroup" ((PVar "path") (PVar "cs")) (EBinOp "++" (EApp (EApp (EVar "dupClauseOccs") (EVar "path")) (EVar "cs")) (EApp (EApp (EVar "dupAggregateOcc") (EVar "path")) (EVar "cs"))))
(DTypeSig false "dupClauseOccs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupOcc")))))
(DFunDef false "dupClauseOccs" ((PVar "path") (PVar "cs")) (EApp (EApp (EVar "map") (EApp (EVar "clauseOcc") (EVar "path"))) (EApp (EApp (EVar "filterList") (EVar "reportsAlone")) (EVar "cs"))))
(DTypeSig false "reportsAlone" (TyFun (TyCon "DupClause") (TyCon "Bool")))
(DFunDef false "reportsAlone" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "c") "dcCost") (EVar "dupComplexityThreshold")) (EApp (EVar "not") (EFieldAccess (EVar "c") "dcPure"))))
(DTypeSig false "clauseOcc" (TyFun (TyCon "String") (TyFun (TyCon "DupClause") (TyCon "DupOcc"))))
(DFunDef false "clauseOcc" ((PVar "path") (PVar "c")) (ERecordCreate "DupOcc" ((fa "occFile" (EVar "path")) (fa "occLine" (EFieldAccess (EVar "c") "dcLine")) (fa "occName" (EFieldAccess (EVar "c") "dcName")) (fa "occKey" (EFieldAccess (EVar "c") "dcKey")))))
(DTypeSig false "dupAggregateOcc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupOcc")))))
(DFunDef false "dupAggregateOcc" (PWild (PList)) (EListLit))
(DFunDef false "dupAggregateOcc" (PWild (PList PWild)) (EListLit))
(DFunDef false "dupAggregateOcc" ((PVar "path") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "dupGroupCost") (EBinOp "::" (EVar "c") (EVar "cs"))) (EVar "dupComplexityThreshold")) (EApp (EVar "not") (EApp (EApp (EVar "allList") (EVar "dcPureOf")) (EBinOp "::" (EVar "c") (EVar "cs"))))) (EListLit (ERecordCreate "DupOcc" ((fa "occFile" (EVar "path")) (fa "occLine" (EApp (EApp (EVar "dupAnchorLine") (EBinOp "::" (EVar "c") (EVar "cs"))) (EFieldAccess (EVar "c") "dcLine"))) (fa "occName" (EFieldAccess (EVar "c") "dcName")) (fa "occKey" (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "dcKeyOf")) (EBinOp "::" (EVar "c") (EVar "cs")))))))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dupAnchorLine" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "dupAnchorLine" ((PVar "cs") (PVar "fallback")) (EApp (EApp (EApp (EVar "option") (EVar "fallback")) (ELam ((PVar "c")) (EFieldAccess (EVar "c") "dcLine"))) (EApp (EApp (EVar "find") (EVar "reportsAlone")) (EVar "cs"))))
(DTypeSig false "dcKeyOf" (TyFun (TyCon "DupClause") (TyCon "String")))
(DFunDef false "dcKeyOf" ((PVar "c")) (EFieldAccess (EVar "c") "dcKey"))
(DTypeSig false "dcPureOf" (TyFun (TyCon "DupClause") (TyCon "Bool")))
(DFunDef false "dcPureOf" ((PVar "c")) (EFieldAccess (EVar "c") "dcPure"))
(DTypeSig false "dupGroupCost" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyCon "Int")))
(DFunDef false "dupGroupCost" ((PVar "cs")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "dcCost"))) (EVar "cs"))))
(DTypeSig false "locLineOf" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Int")))
(DFunDef false "locLineOf" ((PCon "Some" (PCon "Loc" PWild (PVar "l") PWild PWild PWild))) (EVar "l"))
(DFunDef false "locLineOf" ((PCon "None")) (ELit (LInt 1)))
(DTypeSig false "emitDupGroup" (TyFun (TyApp (TyCon "List") (TyCon "DupOcc")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "emitDupGroup" ((PVar "occs")) (EBlock (DoLet false false (PVar "files") (EApp (EVar "distinctFiles") (EVar "occs"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "dupFinding") (EVar "files"))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "occ")) (ETuple (EFieldAccess (EVar "occ") "occFile") (EFieldAccess (EVar "occ") "occLine")))) (EVar "occs"))))))
(DTypeSig false "dupFinding" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DupOcc") (TyCon "Finding"))))
(DFunDef false "dupFinding" ((PVar "files") (PRec "DupOcc" ((rf "occFile" None) (rf "occLine" None) (rf "occName" None)) true)) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "occFile")))) (EVar "files"))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDuplicateBody")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "function '")) (EApp (EVar "$core.display") (EVar "occName"))) (ELit (LString "' has a body structurally identical to a definition in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "others")))) (ELit (LString " — consolidate into a shared module")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EVar "lineLoc") (EVar "occFile")) (EVar "occLine")))) (fa "fix" (EVar "noFix")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Pat" true) (mem "FieldAssign" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "filterList" false) (mem "reverseL" false) (mem "joinWith" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "insertInPlace" false) (mem "has" false) (mem "getOr" false) (mem "keys" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sortOn" false))))
(DUse false (UseGroup ("ir" "sexp") ((mem "exprSexp" false) (mem "patSexp" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "DupClause" true) (mem "Finding" true) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "lineLoc" false) (mem "isCtorName" false) (mem "ruleNameDuplicateBody" false) (mem "unwrapLoc" false))))
(DTypeSig false "dupComplexityThreshold" (TyCon "Int"))
(DFunDef false "dupComplexityThreshold" () (ELit (LInt 10)))
(DTypeSig true "clauseKey" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "clauseKey" ((PVar "pats") (PVar "body")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "|"))) (EApp (EApp (EMethodRef "map") (EVar "patSexp")) (EVar "pats"))))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))))
(DTypeSig true "nodeCount" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "nodeCount" ((PVar "dump")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "dump"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "countOpenParens") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0))) (ELit (LInt 0))))))
(DTypeSig false "countOpenParens" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "countOpenParens" ((PVar "cs") (PVar "n") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "("))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "isPureDataExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isPureDataExpr" ((PVar "e")) (EBlock (DoLet false false (PVar "e2") (EApp (EVar "unwrapLoc") (EVar "e"))) (DoExpr (EMatch (EVar "e2") (arm (PCon "ELit" PWild) () (EVar "True")) (arm (PCon "ENumLit" PWild PWild PWild) () (EVar "True")) (arm (PCon "EWideLit" PWild PWild PWild PWild) () (EVar "True")) (arm (PCon "EVar" PWild) () (EVar "True")) (arm (PCon "ETuple" (PVar "es")) () (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EVar "es"))) (arm (PCon "EListLit" (PVar "es")) () (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EVar "es"))) (arm (PCon "EArrayLit" (PVar "es")) () (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EVar "es"))) (arm (PCon "ERecordCreate" PWild PWild (PVar "fields")) () (EApp (EApp (EVar "allList") (EVar "isPureDataField")) (EVar "fields"))) (arm (PCon "EMapLit" PWild (PVar "kvs")) () (EApp (EApp (EVar "allList") (EVar "isPureDataKv")) (EVar "kvs"))) (arm (PCon "ESetLit" PWild (PVar "es")) () (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EVar "es"))) (arm (PCon "EAnnot" (PVar "inner") PWild) () (EApp (EVar "isPureDataExpr") (EVar "inner"))) (arm (PCon "EUnOp" PWild (PVar "inner") PWild) () (EApp (EVar "isPureDataExpr") (EVar "inner"))) (arm (PCon "EApp" PWild PWild) ((GBool (EApp (EVar "appHeadIsCtor") (EVar "e2")))) (EApp (EApp (EVar "allList") (EVar "isPureDataExpr")) (EApp (EVar "appArgs") (EVar "e2")))) (arm (POr (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "EApp" PWild PWild)) () (EVar "False"))))))
(DTypeSig false "isPureDataField" (TyFun (TyCon "FieldAssign") (TyCon "Bool")))
(DFunDef false "isPureDataField" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "isPureDataExpr") (EVar "e")))
(DTypeSig false "isPureDataKv" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Bool")))
(DFunDef false "isPureDataKv" ((PTuple (PVar "k") (PVar "v"))) (EBinOp "&&" (EApp (EVar "isPureDataExpr") (EVar "k")) (EApp (EVar "isPureDataExpr") (EVar "v"))))
(DTypeSig false "appHeadIsCtor" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "appHeadIsCtor" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EVar" (PVar "name")) () (EApp (EVar "isCtorName") (EVar "name"))) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EVar "appHeadIsCtor") (EVar "f"))) (arm PWild () (EVar "False"))))
(DTypeSig false "appArgs" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "appArgs" ((PVar "e")) (EApp (EVar "reverseL") (EApp (EVar "appArgsRev") (EVar "e"))))
(DTypeSig false "appArgsRev" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))
(DFunDef false "appArgsRev" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "a")) () (EBinOp "::" (EVar "a") (EApp (EVar "appArgsRev") (EVar "f")))) (arm PWild () (EListLit))))
(DData Public "DupOcc" () ((variant "DupOcc" (ConNamed (field "occFile" (TyCon "String")) (field "occLine" (TyCon "Int")) (field "occName" (TyCon "String")) (field "occKey" (TyCon "String"))))) ())
(DTypeSig true "dupJoin" (TyFun (TyApp (TyCon "List") (TyCon "DupOcc")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "dupJoin" ((PVar "occs")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "bucketsWhere") (ELam ((PVar "occ")) (EFieldAccess (EVar "occ") "occKey"))) (EVar "spansFiles")) (EVar "occs")) (EApp (EDictApp "flatMap") (EVar "emitDupGroup"))) (EVar "dedupeFindings")))
(DTypeSig true "bucketsWhere" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "bucketsWhere" ((PVar "keyOf") (PVar "wanted") (PVar "items")) (EBlock (DoLet false false (PVar "buckets") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "item")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "keyOf") (EVar "item"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EBinOp "::" (EVar "item") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "buckets")))) (EVar "buckets")))))) (EVar "items"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "keys") (EVar "buckets")) (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EApp (EVar "wanted") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "buckets")))))) (EVar "sortUniqS")) (EApp (EMethodRef "map") (ELam ((PVar "key")) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "key")) (EVar "buckets")))))))))
(DTypeSig false "dedupeFindings" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "dedupeFindings" ((PVar "fs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "dedupeFindingsGo") (EVar "seen")) (EVar "fs")))))
(DTypeSig false "dedupeFindingsGo" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "dedupeFindingsGo" (PWild (PList)) (EListLit))
(DFunDef false "dedupeFindingsGo" ((PVar "seen") (PCons (PVar "f") (PVar "rest"))) (EIf (EApp (EApp (EVar "has") (EApp (EVar "findingDedupeKey") (EVar "f"))) (EVar "seen")) (EApp (EApp (EVar "dedupeFindingsGo") (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EApp (EVar "findingDedupeKey") (EVar "f"))) (ELit LUnit)) (EVar "seen"))) (DoExpr (EBinOp "::" (EVar "f") (EApp (EApp (EVar "dedupeFindingsGo") (EVar "seen")) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "findingDedupeKey" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "findingDedupeKey" ((PVar "f")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "rule"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "dupLocKey") (EFieldAccess (EVar "f") "loc")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "message"))) (ELit (LString ""))))
(DTypeSig false "dupLocKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "dupLocKey" ((PCon "Some" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))))
(DFunDef false "dupLocKey" ((PCon "None")) (ELit (LString "-")))
(DTypeSig false "spansFiles" (TyFun (TyApp (TyCon "List") (TyCon "DupOcc")) (TyCon "Bool")))
(DFunDef false "spansFiles" ((PVar "occs")) (EBinOp ">=" (EApp (EVar "listLen") (EApp (EVar "distinctFiles") (EVar "occs"))) (ELit (LInt 2))))
(DTypeSig false "distinctFiles" (TyFun (TyApp (TyCon "List") (TyCon "DupOcc")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "distinctFiles" ((PVar "occs")) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (ELam ((PVar "occ")) (EFieldAccess (EVar "occ") "occFile"))) (EVar "occs"))))
(DTypeSig true "dupOccsOfClauses" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupOcc")))))
(DFunDef false "dupOccsOfClauses" ((PVar "path") (PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "dupOccsOfGroup") (EVar "path"))) (EApp (EVar "dupClauseGroups") (EVar "clauses"))))
(DTypeSig true "dupClauseOfDecl" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "DupClause"))))
(DFunDef false "dupClauseOfDecl" ((PTuple (PVar "d") (PVar "loc"))) (EMatch (EVar "d") (arm (PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") PWild PWild) () (EBlock (DoLet false false (PVar "dump") (EApp (EVar "exprSexp") (EVar "body"))) (DoExpr (EListLit (ERecordCreate "DupClause" ((fa "dcName" (EVar "name")) (fa "dcLine" (EApp (EVar "locLineOf") (EVar "loc"))) (fa "dcKey" (EApp (EApp (EVar "clauseKey") (EVar "pats")) (EVar "dump"))) (fa "dcCost" (EApp (EVar "nodeCount") (EVar "dump"))) (fa "dcPure" (EApp (EVar "isPureDataExpr") (EVar "body"))))))))) (arm (PCon "DAttrib" PWild (PVar "inner")) () (EApp (EVar "dupClauseOfDecl") (ETuple (EVar "inner") (EVar "loc")))) (arm (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild)) () (EListLit))))
(DTypeSig false "dupClauseGroups" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "DupClause")))))
(DFunDef false "dupClauseGroups" ((PList)) (EListLit))
(DFunDef false "dupClauseGroups" ((PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "same") (PVar "others")) (EApp (EApp (EVar "dupSpanName") (EFieldAccess (EVar "c") "dcName")) (EVar "rest"))) (DoExpr (EBinOp "::" (EBinOp "::" (EVar "c") (EVar "same")) (EApp (EVar "dupClauseGroups") (EVar "others"))))))
(DTypeSig false "dupSpanName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyTuple (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupClause"))))))
(DFunDef false "dupSpanName" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "dupSpanName" ((PVar "nm") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "dcName") (EVar "nm")) (EBlock (DoLet false false (PTuple (PVar "same") (PVar "others")) (EApp (EApp (EVar "dupSpanName") (EVar "nm")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "same")) (EVar "others")))) (EIf (EVar "otherwise") (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dupOccsOfGroup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupOcc")))))
(DFunDef false "dupOccsOfGroup" ((PVar "path") (PVar "cs")) (EBinOp "++" (EApp (EApp (EVar "dupClauseOccs") (EVar "path")) (EVar "cs")) (EApp (EApp (EVar "dupAggregateOcc") (EVar "path")) (EVar "cs"))))
(DTypeSig false "dupClauseOccs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupOcc")))))
(DFunDef false "dupClauseOccs" ((PVar "path") (PVar "cs")) (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseOcc") (EVar "path"))) (EApp (EApp (EVar "filterList") (EVar "reportsAlone")) (EVar "cs"))))
(DTypeSig false "reportsAlone" (TyFun (TyCon "DupClause") (TyCon "Bool")))
(DFunDef false "reportsAlone" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "c") "dcCost") (EVar "dupComplexityThreshold")) (EApp (EVar "not") (EFieldAccess (EVar "c") "dcPure"))))
(DTypeSig false "clauseOcc" (TyFun (TyCon "String") (TyFun (TyCon "DupClause") (TyCon "DupOcc"))))
(DFunDef false "clauseOcc" ((PVar "path") (PVar "c")) (ERecordCreate "DupOcc" ((fa "occFile" (EVar "path")) (fa "occLine" (EFieldAccess (EVar "c") "dcLine")) (fa "occName" (EFieldAccess (EVar "c") "dcName")) (fa "occKey" (EFieldAccess (EVar "c") "dcKey")))))
(DTypeSig false "dupAggregateOcc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "DupOcc")))))
(DFunDef false "dupAggregateOcc" (PWild (PList)) (EListLit))
(DFunDef false "dupAggregateOcc" (PWild (PList PWild)) (EListLit))
(DFunDef false "dupAggregateOcc" ((PVar "path") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "dupGroupCost") (EBinOp "::" (EVar "c") (EVar "cs"))) (EVar "dupComplexityThreshold")) (EApp (EVar "not") (EApp (EApp (EVar "allList") (EVar "dcPureOf")) (EBinOp "::" (EVar "c") (EVar "cs"))))) (EListLit (ERecordCreate "DupOcc" ((fa "occFile" (EVar "path")) (fa "occLine" (EApp (EApp (EVar "dupAnchorLine") (EBinOp "::" (EVar "c") (EVar "cs"))) (EFieldAccess (EVar "c") "dcLine"))) (fa "occName" (EFieldAccess (EVar "c") "dcName")) (fa "occKey" (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "dcKeyOf")) (EBinOp "::" (EVar "c") (EVar "cs")))))))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dupAnchorLine" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "dupAnchorLine" ((PVar "cs") (PVar "fallback")) (EApp (EApp (EApp (EVar "option") (EVar "fallback")) (ELam ((PVar "c")) (EFieldAccess (EVar "c") "dcLine"))) (EApp (EApp (EDictApp "find") (EVar "reportsAlone")) (EVar "cs"))))
(DTypeSig false "dcKeyOf" (TyFun (TyCon "DupClause") (TyCon "String")))
(DFunDef false "dcKeyOf" ((PVar "c")) (EFieldAccess (EVar "c") "dcKey"))
(DTypeSig false "dcPureOf" (TyFun (TyCon "DupClause") (TyCon "Bool")))
(DFunDef false "dcPureOf" ((PVar "c")) (EFieldAccess (EVar "c") "dcPure"))
(DTypeSig false "dupGroupCost" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyCon "Int")))
(DFunDef false "dupGroupCost" ((PVar "cs")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "dcCost"))) (EVar "cs"))))
(DTypeSig false "locLineOf" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Int")))
(DFunDef false "locLineOf" ((PCon "Some" (PCon "Loc" PWild (PVar "l") PWild PWild PWild))) (EVar "l"))
(DFunDef false "locLineOf" ((PCon "None")) (ELit (LInt 1)))
(DTypeSig false "emitDupGroup" (TyFun (TyApp (TyCon "List") (TyCon "DupOcc")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "emitDupGroup" ((PVar "occs")) (EBlock (DoLet false false (PVar "files") (EApp (EVar "distinctFiles") (EVar "occs"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "dupFinding") (EVar "files"))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "occ")) (ETuple (EFieldAccess (EVar "occ") "occFile") (EFieldAccess (EVar "occ") "occLine")))) (EVar "occs"))))))
(DTypeSig false "dupFinding" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DupOcc") (TyCon "Finding"))))
(DFunDef false "dupFinding" ((PVar "files") (PRec "DupOcc" ((rf "occFile" None) (rf "occLine" None) (rf "occName" None)) true)) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "occFile")))) (EVar "files"))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDuplicateBody")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "function '")) (EApp (EVar "$core.display") (EVar "occName"))) (ELit (LString "' has a body structurally identical to a definition in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "others")))) (ELit (LString " — consolidate into a shared module")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EVar "lineLoc") (EVar "occFile")) (EVar "occLine")))) (fa "fix" (EVar "noFix")))))))
