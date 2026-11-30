# META
source_lines=175
stages=DESUGAR,MARK
# SOURCE
{- Which URI names a file, and what each URI shows.

   A file is named by its real path as a percent-encoded `file:` URI, except an
   open document, which keeps the URI the client opened it under. A diagnostic
   belongs to the owner whose judgement produced it, and an owner's latest
   judgement replaces its previous one. An open document shows its own
   analysis's diagnostics; any other file shows the union of its owners'. A URI
   is published when what it shows changes, `[]` once it is empty, and whenever
   an owner restates its file. Real paths are the caller's: nothing here reads
   the file system. -}

import driver.diagnostic_value.{Diag(..), Fix(..), Severity(..)}
import map as M
import set as S
import list.{sortBy}
import percent.{decodeString, encodeString}
import string.{join, split, stripPrefix}

-- An open document by the URI the client opened it under; a project's package
-- graph judgement and its `[target]` judgement by the project's real root
-- directory. The two project judgements are separate owners because an
-- analysis can make one without the other.
public export data Owner =
  | OwnerDoc String
  | OwnerProject String
  | OwnerTarget String
  deriving (Eq, Ord, Debug)

-- Every owner's latest judgement by real path, stamped with the turn that
-- stated it: a file an owner restated after an earlier ledger's turn is
-- published even when what it shows did not change.
export data Ledger = Ledger Int (M.Map Owner (Int, List (String, List Diag)))

export
emptyLedger : Ledger
emptyLedger = Ledger 0 (M.fromList [])

-- [owner]'s new diagnostics by real path, replacing everything it stated before.
export
withOwned : Owner -> List (String, List Diag) -> Ledger -> Ledger
withOwned owner files (Ledger turn owners) =
  Ledger (turn + 1) (M.set owner (turn + 1, mergePaths files) owners)

-- One entry per path, in first-seen order, holding every diagnostic stated for it.
mergePaths : List (String, List Diag) -> List (String, List Diag)
mergePaths files =
  let byPath = M.groupByKey fst files
  map
    (path => (path, flatMap snd (M.getOr [] path byPath)))
    (distinct (map fst files))

distinct : List String -> List String
distinct xs0 = go (S.fromList []) xs0
  where
    go _ [] = []
    go seen (x :: rest)
      | S.has x seen = go seen rest
      | otherwise = x :: go (S.insert x seen) rest

-- The URIs to publish, and what each shows, going from [before] to [after]
-- with [opens] the open documents as (real path, client URI). Restated files
-- come first, in the order their owners stated them.
export
publications : Ledger ->
  Ledger ->
  List (String, String) ->
  List (String, List Diag)
publications (Ledger turn before) (Ledger _ after) opens =
  let open = M.groupByKey fst opens
  let shownBefore = byPath before
  let shownAfter = byPath after
  let restated = restatedPaths turn after
  let restatedSet = S.fromList restated
  let others =
    filter
      (path => not (S.has path restatedSet))
      (M.keys (M.union shownBefore shownAfter))
  let published =
    path =>
      flatMap
        ((uri, old, new) =>
          if S.has path restatedSet || not (sameDiags old new) then
            [(uri, new)]
          else
            [])
        (shownAt open shownBefore shownAfter path)
  flatMap published (restated ++ others)

-- What [path] shows before and after, under each URI that names it.
shownAt : M.Map String (List (String, String)) ->
  M.Map String (List (Owner, List Diag)) ->
  M.Map String (List (Owner, List Diag)) ->
  String ->
  List (String, List Diag, List Diag)
shownAt open before after path = match M.get path open
  Some docs =>
    map ((_, uri) => (uri, ownAt uri before path, ownAt uri after path)) docs
  None => [(fileUri path, unionAt before path, unionAt after path)]

ownAt : String -> M.Map String (List (Owner, List Diag)) -> String -> List Diag
ownAt uri shown path =
  flatMap
    ((owner, ds) => if owner == OwnerDoc uri then ds else [])
    (M.getOr [] path shown)

-- Each owner's diagnostics that no earlier owner states; one owner's own list
-- is kept as it stated it.
unionAt : M.Map String (List (Owner, List Diag)) -> String -> List Diag
unionAt shown path = go [] (M.getOr [] path shown)
  where
    go _ [] = []
    go earlier ((_, ds) :: rest) =
      filter (d => not (any (sameDiag d) earlier)) ds ++ go (ds ++ earlier) rest

byPath : M.Map Owner (Int, List (String, List Diag)) ->
  M.Map String (List (Owner, List Diag))
byPath owners =
  M.foldrWithKey
    (owner (_, files) acc =>
      foldRight
        ((path, ds) m => M.insertWith (++) path [(owner, ds)] m)
        acc
        files)
    (M.fromList [])
    owners

restatedPaths : Int ->
  M.Map Owner (Int, List (String, List Diag)) ->
  List String
restatedPaths turn owners =
  M.values owners
    |> filter (stated => fst stated > turn)
    |> sortBy (a b => compare (fst a) (fst b))
    |> flatMap (stated => map fst (snd stated))
    |> distinct

sameDiags : List Diag -> List Diag -> Bool
sameDiags [] [] = True
sameDiags (x :: xs) (y :: ys) = sameDiag x y && sameDiags xs ys
sameDiags _ _ = False

sameDiag : Diag -> Diag -> Bool
sameDiag (Diag s1 id1 m1 l1 h1 f1) (Diag s2 id2 m2 l2 h2 f2) =
  sameSeverity s1 s2
    && id1 == id2
    && m1 == m2
    && l1 == l2
    && h1 == h2
    && sameFix f1 f2

sameSeverity : Severity -> Severity -> Bool
sameSeverity SevError SevError = True
sameSeverity SevWarning SevWarning = True
sameSeverity _ _ = False

sameFix : Option Fix -> Option Fix -> Bool
sameFix None None = True
sameFix (Some (Fix l1 r1)) (Some (Fix l2 r2)) = l1 == l2 && r1 == r2
sameFix (Some (FixEdits a1 e1)) (Some (FixEdits a2 e2)) = a1 == a2 && e1 == e2
sameFix _ _ = False

-- [path] as a `file:` URI: each segment percent-encoded (RFC 3986), every byte
-- but an unreserved one escaped, as editors spell the URIs they send.
export
fileUri : String -> String
fileUri path = "file://" ++ join "/" (map encodeString (split "/" path))

-- The path a `file:` URI names, its escapes decoded. A URI whose escapes are
-- malformed is a client's raw spelling and keeps its text; a string without the
-- scheme is already a path.
export
uriPath : String -> String
uriPath uri = match stripPrefix "file://" uri
  None => uri
  Some rest => resultOr rest (decodeString rest)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Fix" true) (mem "Severity" true))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("list") ((mem "sortBy" false))))
(DUse false (UseGroup ("percent") ((mem "decodeString" false) (mem "encodeString" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "stripPrefix" false))))
(DData Public "Owner" () ((variant "OwnerDoc" (ConPos (TyCon "String"))) (variant "OwnerProject" (ConPos (TyCon "String"))) (variant "OwnerTarget" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Owner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerTarget" (PVar "$der$a0")) (PCon "OwnerTarget" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Owner")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerTarget" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerTarget" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerTarget" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerTarget" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerTarget" (PVar "$der$a0")) (PCon "OwnerTarget" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Owner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnerDoc" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerDoc ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerProject" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerProject ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerTarget" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerTarget ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Abstract "Ledger" () ((variant "Ledger" (ConPos (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))) ())
(DTypeSig true "emptyLedger" (TyCon "Ledger"))
(DFunDef false "emptyLedger" () (EApp (EApp (EVar "Ledger") (ELit (LInt 0))) (EApp (EVar "M.fromList") (EListLit))))
(DTypeSig true "withOwned" (TyFun (TyCon "Owner") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "Ledger") (TyCon "Ledger")))))
(DFunDef false "withOwned" ((PVar "owner") (PVar "files") (PCon "Ledger" (PVar "turn") (PVar "owners"))) (EApp (EApp (EVar "Ledger") (EBinOp "+" (EVar "turn") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "M.set") (EVar "owner")) (ETuple (EBinOp "+" (EVar "turn") (ELit (LInt 1))) (EApp (EVar "mergePaths") (EVar "files")))) (EVar "owners"))))
(DTypeSig false "mergePaths" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "mergePaths" ((PVar "files")) (EBlock (DoLet false false (PVar "byPath") (EApp (EApp (EVar "M.groupByKey") (EVar "fst")) (EVar "files"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EVar "byPath")))))) (EApp (EVar "distinct") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "files")))))))
(DTypeSig false "distinct" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "distinct" ((PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EApp (EVar "S.has") (EVar "x")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "go") (EApp (EApp (EVar "S.insert") (EVar "x")) (EVar "seen"))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EApp (EVar "S.fromList") (EListLit))) (EVar "xs0"))))
(DTypeSig true "publications" (TyFun (TyCon "Ledger") (TyFun (TyCon "Ledger") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "publications" ((PCon "Ledger" (PVar "turn") (PVar "before")) (PCon "Ledger" PWild (PVar "after")) (PVar "opens")) (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "M.groupByKey") (EVar "fst")) (EVar "opens"))) (DoLet false false (PVar "shownBefore") (EApp (EVar "byPath") (EVar "before"))) (DoLet false false (PVar "shownAfter") (EApp (EVar "byPath") (EVar "after"))) (DoLet false false (PVar "restated") (EApp (EApp (EVar "restatedPaths") (EVar "turn")) (EVar "after"))) (DoLet false false (PVar "restatedSet") (EApp (EVar "S.fromList") (EVar "restated"))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "path")) (EVar "restatedSet"))))) (EApp (EVar "M.keys") (EApp (EApp (EVar "M.union") (EVar "shownBefore")) (EVar "shownAfter"))))) (DoLet false false (PVar "published") (ELam ((PVar "path")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "uri") (PVar "old") (PVar "new"))) (EIf (EBinOp "||" (EApp (EApp (EVar "S.has") (EVar "path")) (EVar "restatedSet")) (EApp (EVar "not") (EApp (EApp (EVar "sameDiags") (EVar "old")) (EVar "new")))) (EListLit (ETuple (EVar "uri") (EVar "new"))) (EListLit)))) (EApp (EApp (EApp (EApp (EVar "shownAt") (EVar "open")) (EVar "shownBefore")) (EVar "shownAfter")) (EVar "path"))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "published")) (EBinOp "++" (EVar "restated") (EVar "others"))))))
(DTypeSig false "shownAt" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "shownAt" ((PVar "open") (PVar "before") (PVar "after") (PVar "path")) (EMatch (EApp (EApp (EVar "M.get") (EVar "path")) (EVar "open")) (arm (PCon "Some" (PVar "docs")) () (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "uri"))) (ETuple (EVar "uri") (EApp (EApp (EApp (EVar "ownAt") (EVar "uri")) (EVar "before")) (EVar "path")) (EApp (EApp (EApp (EVar "ownAt") (EVar "uri")) (EVar "after")) (EVar "path"))))) (EVar "docs"))) (arm (PCon "None") () (EListLit (ETuple (EApp (EVar "fileUri") (EVar "path")) (EApp (EApp (EVar "unionAt") (EVar "before")) (EVar "path")) (EApp (EApp (EVar "unionAt") (EVar "after")) (EVar "path")))))))
(DTypeSig false "ownAt" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "ownAt" ((PVar "uri") (PVar "shown") (PVar "path")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "owner") (PVar "ds"))) (EIf (EBinOp "==" (EVar "owner") (EApp (EVar "OwnerDoc") (EVar "uri"))) (EVar "ds") (EListLit)))) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EVar "shown"))))
(DTypeSig false "unionAt" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "unionAt" ((PVar "shown") (PVar "path")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "earlier") (PCons (PTuple PWild (PVar "ds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "sameDiag") (EVar "d"))) (EVar "earlier"))))) (EVar "ds")) (EApp (EApp (EVar "go") (EBinOp "++" (EVar "ds") (EVar "earlier"))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EListLit)) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EVar "shown")))))
(DTypeSig false "byPath" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "byPath" ((PVar "owners")) (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "owner") (PTuple PWild (PVar "files")) (PVar "acc")) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PTuple (PVar "path") (PVar "ds")) (PVar "m")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "path")) (EListLit (ETuple (EVar "owner") (EVar "ds")))) (EVar "m")))) (EVar "acc")) (EVar "files")))) (EApp (EVar "M.fromList") (EListLit))) (EVar "owners")))
(DTypeSig false "restatedPaths" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "restatedPaths" ((PVar "turn") (PVar "owners")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "M.values") (EVar "owners")) (EApp (EVar "filter") (ELam ((PVar "stated")) (EBinOp ">" (EApp (EVar "fst") (EVar "stated")) (EVar "turn"))))) (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b")))))) (EApp (EVar "flatMap") (ELam ((PVar "stated")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "snd") (EVar "stated")))))) (EVar "distinct")))
(DTypeSig false "sameDiags" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Bool"))))
(DFunDef false "sameDiags" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameDiags" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "&&" (EApp (EApp (EVar "sameDiag") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "sameDiags") (EVar "xs")) (EVar "ys"))))
(DFunDef false "sameDiags" (PWild PWild) (EVar "False"))
(DTypeSig false "sameDiag" (TyFun (TyCon "Diag") (TyFun (TyCon "Diag") (TyCon "Bool"))))
(DFunDef false "sameDiag" ((PCon "Diag" (PVar "s1") (PVar "id1") (PVar "m1") (PVar "l1") (PVar "h1") (PVar "f1")) (PCon "Diag" (PVar "s2") (PVar "id2") (PVar "m2") (PVar "l2") (PVar "h2") (PVar "f2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameSeverity") (EVar "s1")) (EVar "s2")) (EBinOp "==" (EVar "id1") (EVar "id2"))) (EBinOp "==" (EVar "m1") (EVar "m2"))) (EBinOp "==" (EVar "l1") (EVar "l2"))) (EBinOp "==" (EVar "h1") (EVar "h2"))) (EApp (EApp (EVar "sameFix") (EVar "f1")) (EVar "f2"))))
(DTypeSig false "sameSeverity" (TyFun (TyCon "Severity") (TyFun (TyCon "Severity") (TyCon "Bool"))))
(DFunDef false "sameSeverity" ((PCon "SevError") (PCon "SevError")) (EVar "True"))
(DFunDef false "sameSeverity" ((PCon "SevWarning") (PCon "SevWarning")) (EVar "True"))
(DFunDef false "sameSeverity" (PWild PWild) (EVar "False"))
(DTypeSig false "sameFix" (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyCon "Bool"))))
(DFunDef false "sameFix" ((PCon "None") (PCon "None")) (EVar "True"))
(DFunDef false "sameFix" ((PCon "Some" (PCon "Fix" (PVar "l1") (PVar "r1"))) (PCon "Some" (PCon "Fix" (PVar "l2") (PVar "r2")))) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "==" (EVar "r1") (EVar "r2"))))
(DFunDef false "sameFix" ((PCon "Some" (PCon "FixEdits" (PVar "a1") (PVar "e1"))) (PCon "Some" (PCon "FixEdits" (PVar "a2") (PVar "e2")))) (EBinOp "&&" (EBinOp "==" (EVar "a1") (EVar "a2")) (EBinOp "==" (EVar "e1") (EVar "e2"))))
(DFunDef false "sameFix" (PWild PWild) (EVar "False"))
(DTypeSig true "fileUri" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fileUri" ((PVar "path")) (EBinOp "++" (ELit (LString "file://")) (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "map") (EVar "encodeString")) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))))
(DTypeSig true "uriPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "uriPath" ((PVar "uri")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "file://"))) (EVar "uri")) (arm (PCon "None") () (EVar "uri")) (arm (PCon "Some" (PVar "rest")) () (EApp (EApp (EVar "resultOr") (EVar "rest")) (EApp (EVar "decodeString") (EVar "rest"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Fix" true) (mem "Severity" true))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("list") ((mem "sortBy" false))))
(DUse false (UseGroup ("percent") ((mem "decodeString" false) (mem "encodeString" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "stripPrefix" false))))
(DData Public "Owner" () ((variant "OwnerDoc" (ConPos (TyCon "String"))) (variant "OwnerProject" (ConPos (TyCon "String"))) (variant "OwnerTarget" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Owner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerTarget" (PVar "$der$a0")) (PCon "OwnerTarget" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Owner")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerTarget" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerTarget" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerTarget" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerTarget" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerTarget" (PVar "$der$a0")) (PCon "OwnerTarget" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Owner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnerDoc" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerDoc ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerProject" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerProject ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerTarget" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerTarget ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Abstract "Ledger" () ((variant "Ledger" (ConPos (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))) ())
(DTypeSig true "emptyLedger" (TyCon "Ledger"))
(DFunDef false "emptyLedger" () (EApp (EApp (EVar "Ledger") (ELit (LInt 0))) (EApp (EVar "M.fromList") (EListLit))))
(DTypeSig true "withOwned" (TyFun (TyCon "Owner") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "Ledger") (TyCon "Ledger")))))
(DFunDef false "withOwned" ((PVar "owner") (PVar "files") (PCon "Ledger" (PVar "turn") (PVar "owners"))) (EApp (EApp (EVar "Ledger") (EBinOp "+" (EVar "turn") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "M.set") (EVar "owner")) (ETuple (EBinOp "+" (EVar "turn") (ELit (LInt 1))) (EApp (EVar "mergePaths") (EVar "files")))) (EVar "owners"))))
(DTypeSig false "mergePaths" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "mergePaths" ((PVar "files")) (EBlock (DoLet false false (PVar "byPath") (EApp (EApp (EVar "M.groupByKey") (EVar "fst")) (EVar "files"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EVar "byPath")))))) (EApp (EVar "distinct") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "files")))))))
(DTypeSig false "distinct" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "distinct" ((PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EApp (EVar "S.has") (EVar "x")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "go") (EApp (EApp (EVar "S.insert") (EVar "x")) (EVar "seen"))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EApp (EVar "S.fromList") (EListLit))) (EVar "xs0"))))
(DTypeSig true "publications" (TyFun (TyCon "Ledger") (TyFun (TyCon "Ledger") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "publications" ((PCon "Ledger" (PVar "turn") (PVar "before")) (PCon "Ledger" PWild (PVar "after")) (PVar "opens")) (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "M.groupByKey") (EVar "fst")) (EVar "opens"))) (DoLet false false (PVar "shownBefore") (EApp (EVar "byPath") (EVar "before"))) (DoLet false false (PVar "shownAfter") (EApp (EVar "byPath") (EVar "after"))) (DoLet false false (PVar "restated") (EApp (EApp (EVar "restatedPaths") (EVar "turn")) (EVar "after"))) (DoLet false false (PVar "restatedSet") (EApp (EVar "S.fromList") (EVar "restated"))) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "path")) (EVar "restatedSet"))))) (EApp (EVar "M.keys") (EApp (EApp (EVar "M.union") (EVar "shownBefore")) (EVar "shownAfter"))))) (DoLet false false (PVar "published") (ELam ((PVar "path")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "uri") (PVar "old") (PVar "new"))) (EIf (EBinOp "||" (EApp (EApp (EVar "S.has") (EVar "path")) (EVar "restatedSet")) (EApp (EVar "not") (EApp (EApp (EVar "sameDiags") (EVar "old")) (EVar "new")))) (EListLit (ETuple (EVar "uri") (EVar "new"))) (EListLit)))) (EApp (EApp (EApp (EApp (EVar "shownAt") (EVar "open")) (EVar "shownBefore")) (EVar "shownAfter")) (EVar "path"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "published")) (EBinOp "++" (EVar "restated") (EVar "others"))))))
(DTypeSig false "shownAt" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "shownAt" ((PVar "open") (PVar "before") (PVar "after") (PVar "path")) (EMatch (EApp (EApp (EVar "M.get") (EVar "path")) (EVar "open")) (arm (PCon "Some" (PVar "docs")) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "uri"))) (ETuple (EVar "uri") (EApp (EApp (EApp (EVar "ownAt") (EVar "uri")) (EVar "before")) (EVar "path")) (EApp (EApp (EApp (EVar "ownAt") (EVar "uri")) (EVar "after")) (EVar "path"))))) (EVar "docs"))) (arm (PCon "None") () (EListLit (ETuple (EApp (EVar "fileUri") (EVar "path")) (EApp (EApp (EVar "unionAt") (EVar "before")) (EVar "path")) (EApp (EApp (EVar "unionAt") (EVar "after")) (EVar "path")))))))
(DTypeSig false "ownAt" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "ownAt" ((PVar "uri") (PVar "shown") (PVar "path")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "owner") (PVar "ds"))) (EIf (EBinOp "==" (EVar "owner") (EApp (EVar "OwnerDoc") (EVar "uri"))) (EVar "ds") (EListLit)))) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EVar "shown"))))
(DTypeSig false "unionAt" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "unionAt" ((PVar "shown") (PVar "path")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "earlier") (PCons (PTuple PWild (PVar "ds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "sameDiag") (EVar "d"))) (EVar "earlier"))))) (EVar "ds")) (EApp (EApp (EVar "go") (EBinOp "++" (EVar "ds") (EVar "earlier"))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EListLit)) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EVar "shown")))))
(DTypeSig false "byPath" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "byPath" ((PVar "owners")) (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "owner") (PTuple PWild (PVar "files")) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PTuple (PVar "path") (PVar "ds")) (PVar "m")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "path")) (EListLit (ETuple (EVar "owner") (EVar "ds")))) (EVar "m")))) (EVar "acc")) (EVar "files")))) (EApp (EVar "M.fromList") (EListLit))) (EVar "owners")))
(DTypeSig false "restatedPaths" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "restatedPaths" ((PVar "turn") (PVar "owners")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "M.values") (EVar "owners")) (EApp (EMethodRef "filter") (ELam ((PVar "stated")) (EBinOp ">" (EApp (EVar "fst") (EVar "stated")) (EVar "turn"))))) (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b")))))) (EApp (EDictApp "flatMap") (ELam ((PVar "stated")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "snd") (EVar "stated")))))) (EVar "distinct")))
(DTypeSig false "sameDiags" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Bool"))))
(DFunDef false "sameDiags" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameDiags" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "&&" (EApp (EApp (EVar "sameDiag") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "sameDiags") (EVar "xs")) (EVar "ys"))))
(DFunDef false "sameDiags" (PWild PWild) (EVar "False"))
(DTypeSig false "sameDiag" (TyFun (TyCon "Diag") (TyFun (TyCon "Diag") (TyCon "Bool"))))
(DFunDef false "sameDiag" ((PCon "Diag" (PVar "s1") (PVar "id1") (PVar "m1") (PVar "l1") (PVar "h1") (PVar "f1")) (PCon "Diag" (PVar "s2") (PVar "id2") (PVar "m2") (PVar "l2") (PVar "h2") (PVar "f2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameSeverity") (EVar "s1")) (EVar "s2")) (EBinOp "==" (EVar "id1") (EVar "id2"))) (EBinOp "==" (EVar "m1") (EVar "m2"))) (EBinOp "==" (EVar "l1") (EVar "l2"))) (EBinOp "==" (EVar "h1") (EVar "h2"))) (EApp (EApp (EVar "sameFix") (EVar "f1")) (EVar "f2"))))
(DTypeSig false "sameSeverity" (TyFun (TyCon "Severity") (TyFun (TyCon "Severity") (TyCon "Bool"))))
(DFunDef false "sameSeverity" ((PCon "SevError") (PCon "SevError")) (EVar "True"))
(DFunDef false "sameSeverity" ((PCon "SevWarning") (PCon "SevWarning")) (EVar "True"))
(DFunDef false "sameSeverity" (PWild PWild) (EVar "False"))
(DTypeSig false "sameFix" (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyCon "Bool"))))
(DFunDef false "sameFix" ((PCon "None") (PCon "None")) (EVar "True"))
(DFunDef false "sameFix" ((PCon "Some" (PCon "Fix" (PVar "l1") (PVar "r1"))) (PCon "Some" (PCon "Fix" (PVar "l2") (PVar "r2")))) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "==" (EVar "r1") (EVar "r2"))))
(DFunDef false "sameFix" ((PCon "Some" (PCon "FixEdits" (PVar "a1") (PVar "e1"))) (PCon "Some" (PCon "FixEdits" (PVar "a2") (PVar "e2")))) (EBinOp "&&" (EBinOp "==" (EVar "a1") (EVar "a2")) (EBinOp "==" (EVar "e1") (EVar "e2"))))
(DFunDef false "sameFix" (PWild PWild) (EVar "False"))
(DTypeSig true "fileUri" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fileUri" ((PVar "path")) (EBinOp "++" (ELit (LString "file://")) (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EMethodRef "map") (EVar "encodeString")) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))))
(DTypeSig true "uriPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "uriPath" ((PVar "uri")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "file://"))) (EVar "uri")) (arm (PCon "None") () (EVar "uri")) (arm (PCon "Some" (PVar "rest")) () (EApp (EApp (EVar "resultOr") (EVar "rest")) (EApp (EVar "decodeString") (EVar "rest"))))))
