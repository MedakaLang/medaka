# META
source_lines=405
stages=DESUGAR,MARK
# SOURCE
{- Which URI names a file, and what each URI shows.

   A file is named by its real path as a percent-encoded `file:` URI, except an
   open document, which keeps the URI the client opened it under. An open
   document shows its own analysis's diagnostics. Any other file shows, for each
   question asked of it, what the most recent judgement that stated it says: a
   module's diagnostics, its project's package graph and the keys only a
   project's own manifest is judged for are questions shown together. What a
   project's package graph says of a manifest because of the project's root is
   a question each project answers for itself: a file shows every project's
   latest answer at once, so one project's clean reading clears none of
   another's. A judgement states every file it read, a clean one as `[]`. An
   owner that stops reading a file, or a document that is closed, takes its
   statement back, and the file shows what the owners that still read it
   state. A URI is published when what it shows changes, `[]` once it is
   empty or no longer names its file, and whenever a document restates its
   file or another owner restates it with something to show. Real paths are
   the caller's: nothing here reads the file system. -}

import driver.diagnostic_value.{Diag}
import map as M
import set as S
import list.{lookup, maximumBy, uniqueBy, sortOn}
import percent.{decodeString, encodeString}
import string.{
  join,
  split,
  stripPrefix,
  startsWith,
  equalsIgnoreCaseAscii,
  toChars,
  startCursor,
  nextChar,
}
import char.{isAlphaAscii, isAlphaNumAscii}
import support.util.{dedupBy}

-- An open document by the URI the client opened it under; and, by a project's
-- real root directory, its package graph's judgement of what any reader of a
-- manifest finds, of what depends on the project's root (the faults
-- `driver.package_graph.rootDependent` picks, and the requirements the root
-- replaced), and of the keys only its own manifest is judged for. A graph
-- that reads a manifest as a dependency's never asks about that manifest's
-- root-only keys.
public export data Owner =
  | OwnerDoc String
  | OwnerProject String
  | OwnerRootGraph String
  | OwnerRootKeys String
  deriving (Eq, Ord, Debug)

-- The owners that judge for the project whose real root directory is [dir].
export
projectOwners : String -> List Owner
projectOwners dir = [OwnerProject dir, OwnerRootGraph dir, OwnerRootKeys dir]

-- The question an owner's judgement of a file answers. A file that is not open
-- shows, for each question in this order, the most recent statement of it,
-- whichever owner made that one; of `OfRootGraph`, every owner's own.
data Question =
  | OfModule
  | OfGraph
  | OfRootGraph
  | OfRootKeys
  deriving (Eq, Ord, Debug)

questionOf : Owner -> Question
questionOf (OwnerDoc _) = OfModule
questionOf (OwnerProject _) = OfGraph
questionOf (OwnerRootGraph _) = OfRootGraph
questionOf (OwnerRootKeys _) = OfRootKeys

-- Every owner's latest judgement by real path, stamped with the turn that
-- stated it; each file's standing statements by the owner that made each, with
-- its turn; each file's URIs that hold a non-empty publication of it, with
-- what each holds; and the project directory each document, open or closed,
-- last stated.
export data Ledger = Ledger {
  lgTurn : Int,
  lgOwners : M.Map Owner (Int, List (String, List Diag)),
  lgStated : M.Map String (M.Map Owner (Int, List Diag)),
  lgShown : M.Map String (List (String, List Diag)),
  lgHomes : M.Map String String,
}

export
emptyLedger : Ledger
emptyLedger = Ledger {
  lgTurn = 0,
  lgOwners = M.fromList [],
  lgStated = M.fromList [],
  lgShown = M.fromList [],
  lgHomes = M.fromList [],
}

-- [ledger] with the document open under [uri] now in the project whose real
-- directory is [dir], and the directory of the project it was in when that
-- differs. The caller decides whether the project it left still exists.
export
homing : String -> String -> Ledger -> (Option String, Ledger)
homing uri dir ledger =
  let left = do
    home <- M.get uri ledger.lgHomes
    if home == dir then None else Some home
  (left, { ledger | lgHomes = M.insert uri dir ledger.lgHomes })

-- [owner]'s new diagnostics by real path, replacing everything it stated
-- before. A file it stated before and leaves is taken back.
export
withOwned : Owner -> List (String, List Diag) -> Ledger -> Ledger
withOwned owner files ledger =
  let turn = ledger.lgTurn + 1
  let stated = mergePaths files
  let statedPaths = S.fromList (map fst stated)
  let left =
    ownedFiles owner ledger
      |> map fst
      |> filter (path => not (S.has path statedPaths))
  let restated =
    fold
      (acc (path, ds) => stating owner turn path ds acc)
      ledger.lgStated
      stated
  { ledger |
    lgTurn = turn,
    lgOwners = M.insert owner (turn, stated) ledger.lgOwners,
    lgStated = fold (acc path => retracting owner path acc) restated left,
  }

-- [ledger] with the document open under [uri] closed, and the URIs to publish
-- with [opens] the documents still open: each file it stated shows what the
-- remaining statements say. Nothing is published under [uri], which keeps
-- what it holds. The project the document was in stays its home: it is asked
-- about again when the document is reopened.
export
closing : String ->
  List (String, String) ->
  Ledger ->
  (List (String, List Diag), Ledger)
closing uri opens ledger =
  let owner = OwnerDoc uri
  let files = map fst (ownedFiles owner ledger)
  let after = { ledger |
    lgOwners = M.delete owner ledger.lgOwners,
    lgStated =
      fold (acc path => retracting owner path acc) ledger.lgStated files,
  }
  let open = M.groupOn fst opens
  let looked =
    map
      (path =>
        let (out, holding) = publishedAt open after False path
        let kept = filter ((u, _) => u == uri) (M.getOr [] path ledger.lgShown)
        (path, (notUnder uri out, notUnder uri holding ++ kept)))
      files
  recorded looked after

-- Of the documents open under [open], in their order, those other than [uri]
-- whose last analysis stated the file at the real path [path].
export
readersOf : String -> String -> List String -> Ledger -> List String
readersOf uri path open ledger =
  let statements = M.getOr (M.fromList []) path ledger.lgStated
  filter (u => u /= uri && M.has (OwnerDoc u) statements) open

-- [xs] without the entries under [uri].
notUnder : String -> List (String, List Diag) -> List (String, List Diag)
notUnder uri xs = filter ((u, _) => u /= uri) xs

ownedFiles : Owner -> Ledger -> List (String, List Diag)
ownedFiles owner ledger = snd (M.getOr (0, []) owner ledger.lgOwners)

stating : Owner ->
  Int ->
  String ->
  List Diag ->
  M.Map String (M.Map Owner (Int, List Diag)) ->
  M.Map String (M.Map Owner (Int, List Diag))
stating owner turn path ds stated =
  let statements = M.getOr (M.fromList []) path stated
  M.insert path (M.insert owner (turn, ds) statements) stated

retracting : Owner ->
  String ->
  M.Map String (M.Map Owner (Int, List Diag)) ->
  M.Map String (M.Map Owner (Int, List Diag))
retracting owner path stated =
  let statements = M.delete owner (M.getOr (M.fromList []) path stated)
  if M.isEmpty statements then
    M.delete path stated
  else
    M.insert path statements stated

-- What [uri], a document of the file at [path], was last published to hold.
export
shownTo : String -> String -> Ledger -> List Diag
shownTo uri path ledger =
  optionOr [] (lookup uri (M.getOr [] path ledger.lgShown))

-- One entry per path, in first-seen order, holding every diagnostic stated for it.
mergePaths : List (String, List Diag) -> List (String, List Diag)
mergePaths files =
  let byPath = M.groupOn fst files
  map
    (path => (path, flatMap snd (M.getOr [] path byPath)))
    (dedupBy (s => s) (map fst files))

-- The URIs to publish, and what each shows, going from [before] to [after]
-- with [opens] the open documents as (real path, client URI); and [after]
-- recording what each URI then holds. The files looked at are those an owner
-- judged since [before] states or left. First come the files a document
-- restated or another owner restated with something to show, in the order
-- their owners stated them, each published; then the files only stated clean
-- by a project's judgements, and the files left, each published when what it
-- shows changed.
export
publications : Ledger ->
  Ledger ->
  List (String, String) ->
  (List (String, List Diag), Ledger)
publications before after opens =
  let open = M.groupOn fst opens
  let judged =
    M.entries after.lgOwners
      |> filter (entry => fst (snd entry) > before.lgTurn)
      |> sortOn (entry => fst (snd entry))
  let statements =
    flatMap (entry => map (file => (fst entry, file)) (snd (snd entry))) judged
  let loud =
    statements
      |> filter ((owner, (_, ds)) =>
        questionOf owner == OfModule || not (isEmpty ds))
      |> map (b => fst (snd b))
      |> dedupBy (s => s)
  let loudSet = S.fromList loud
  let quiet =
    map (b => fst (snd b)) statements
        ++ flatMap (entry => map fst (ownedFiles (fst entry) before)) judged
      |> filter (path => not (S.has path loudSet))
      |> dedupBy (s => s)
  let looked =
    map (path => (path, publishedAt open after True path)) loud
      ++ map (path => (path, publishedAt open after False path)) quiet
  recorded looked after

-- What each looked-at file publishes, and [ledger] recording what its URIs
-- then hold.
recorded : List (String, (List (String, List Diag), List (String, List Diag))) ->
  Ledger ->
  (List (String, List Diag), Ledger)
recorded looked ledger =
  let shown =
    fold
      (acc (path, (_, holding)) =>
        if isEmpty holding then
          M.delete path acc
        else
          M.insert path holding acc)
      ledger.lgShown
      looked
  (flatMap (b => fst (snd b)) looked, { ledger | lgShown = shown })

-- What [path] publishes, and what each URI that names it then holds: a URI that
-- names it, when what it shows changed or [restated]; `[]` on a URI that held
-- it and no longer names it.
publishedAt : M.Map String (List (String, String)) ->
  Ledger ->
  Bool ->
  String ->
  (List (String, List Diag), List (String, List Diag))
publishedAt open ledger restated path =
  let uris = match M.get path open
    Some docs => map snd docs
    None => [fileUri path]
  let held = M.getOr [] path ledger.lgShown
  let showing = map (uri => (uri, shownAt open ledger path uri)) uris
  let changed =
    filter
      ((uri, ds) => restated || optionOr [] (lookup uri held) /= ds)
      showing
  let gone =
    held
      |> filter ((uri, _) => not (elem uri uris))
      |> map ((uri, _) => (uri, []))
  (changed ++ gone, filter ((_, ds) => not (isEmpty ds)) showing)

shownAt : M.Map String (List (String, String)) ->
  Ledger ->
  String ->
  String ->
  List Diag
shownAt open ledger path uri = match M.get path open
  Some _ => optionOr [] (lookup path (ownedFiles (OwnerDoc uri) ledger))
  None =>
    M.getOr (M.fromList []) path ledger.lgStated
      |> M.entries
      |> M.groupOn (statement => questionOf (fst statement))
      |> M.entries
      |> flatMap ((question, statements) => answerOf question statements)

-- What a file shows of one question's statements: of what depends on the root
-- that judged a graph, every owner's, each diagnostic once; of any other
-- question, the most recent.
answerOf : Question -> List (Owner, (Int, List Diag)) -> List Diag
answerOf OfRootGraph statements =
  uniqueBy (==) (flatMap (b => snd (snd b)) statements)
answerOf OfModule statements = latestOf statements
answerOf OfGraph statements = latestOf statements
answerOf OfRootKeys statements = latestOf statements

-- The diagnostics of the most recent of one question's statements.
latestOf : List (Owner, (Int, List Diag)) -> List Diag
latestOf statements =
  match maximumBy (a b => compare (fst (snd a)) (fst (snd b))) statements
    Some (_, (_, ds)) => ds
    None => []

-- [path] as a `file:` URI: each segment percent-encoded (RFC 3986), every byte
-- but an unreserved one escaped, as editors spell the URIs they send.
export
fileUri : String -> String
fileUri path = "file://" ++ join "/" (map encodeString (split "/" path))

-- The path on this machine [uri] names, its escapes decoded, or `None` when it
-- names no local file. A URI whose escapes are malformed is a client's raw
-- spelling and keeps its text.
export
uriLocalPath : String -> Option String
uriLocalPath uri = map decodedOf (spelledPath uri)

-- The paths a client's URI can name on this machine: its decoded path, then
-- its text as spelled when that differs; none when it names no local file. A
-- raw `%` in a client's spelling is ambiguous, so the caller that can read the
-- file system picks the one that exists.
export
uriSpellings : String -> List String
uriSpellings uri = match spelledPath uri
  None => []
  Some spelled => dedupBy (s => s) [decodedOf spelled, spellingText spelled]

-- A local path's spelling: `Plain` text is the path as written, `Percent` text
-- is the path of a `file:` URI, whose escapes are still to be decoded. The two
-- are two spellings of one path, not failure and success.
-- lint-disable-next-line rule-clone-type
data PathSpelling = Plain String | Percent String

-- The text that spells the local path [uri] names, and which spelling it is.
-- A `file:` URI names the path after an empty or `localhost` authority (RFC
-- 8089 §2), or after the scheme when it has no authority; a URI of another
-- scheme, or of another host, names none. A string with no scheme is already a
-- path, as written.
spelledPath : String -> Option PathSpelling
spelledPath uri = match schemeOf uri
  None => Some (Plain uri)
  Some (scheme, rest) =>
    if equalsIgnoreCaseAscii scheme "file" then
      map Percent (localPart rest)
    else
      None

decodedOf : PathSpelling -> String
decodedOf (Plain text) = text
decodedOf (Percent text) = resultOr text (decodeString text)

spellingText : PathSpelling -> String
spellingText (Plain text) = text
spellingText (Percent text) = text

-- The path of a `file:` URI whose text after the scheme is [whole]: the text
-- between its authority and its first `?` or `#`, which open the query and the
-- fragment (RFC 3986 §3); an escaped `%3F` or `%23` is part of the path.
localPart : String -> Option String
localPart whole = pathAfterAuthority (beforeFirst "#" (beforeFirst "?" whole))

pathAfterAuthority : String -> Option String
pathAfterAuthority rest = match stripPrefix "//" rest
  None => if startsWith "/" rest then Some rest else None
  Some authorityAndPath => match split "/" authorityAndPath
    host :: segment :: more if host == ""
      || equalsIgnoreCaseAscii host "localhost" =>
      Some ("/" ++ join "/" (segment :: more))
    _ => None

-- The text of [s] before the first occurrence of [mark].
beforeFirst : String -> String -> String
beforeFirst mark s = match split mark s
  before :: _ => before
  [] => s

-- [uri]'s scheme and the text after its first `:`. A scheme is a letter, then
-- letters, digits, `+`, `-` or `.` (RFC 3986 §3.1), so a path that is not a
-- URI has none.
schemeOf : String -> Option (String, String)
schemeOf uri = match split ":" uri
  scheme :: next :: more if isScheme scheme =>
    Some (scheme, join ":" (next :: more))
  _ => None

isScheme : String -> Bool
isScheme s = match nextChar (startCursor s)
  Some (first, _) => isAlphaAscii first && all isSchemeChar (toChars s)
  None => False

isSchemeChar : Char -> Bool
isSchemeChar c = isAlphaNumAscii c || c == '+' || c == '-' || c == '.'
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "maximumBy" false) (mem "uniqueBy" false) (mem "sortOn" false))))
(DUse false (UseGroup ("percent") ((mem "decodeString" false) (mem "encodeString" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "stripPrefix" false) (mem "startsWith" false) (mem "equalsIgnoreCaseAscii" false) (mem "toChars" false) (mem "startCursor" false) (mem "nextChar" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isAlphaNumAscii" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedupBy" false))))
(DData Public "Owner" () ((variant "OwnerDoc" (ConPos (TyCon "String"))) (variant "OwnerProject" (ConPos (TyCon "String"))) (variant "OwnerRootGraph" (ConPos (TyCon "String"))) (variant "OwnerRootKeys" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Owner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Owner")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Owner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnerDoc" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerDoc ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerProject" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerProject ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerRootGraph" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerRootGraph ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerRootKeys" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerRootKeys ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "projectOwners" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Owner"))))
(DFunDef false "projectOwners" ((PVar "dir")) (EListLit (EApp (EVar "OwnerProject") (EVar "dir")) (EApp (EVar "OwnerRootGraph") (EVar "dir")) (EApp (EVar "OwnerRootKeys") (EVar "dir"))))
(DData Private "Question" () ((variant "OfModule" (ConPos)) (variant "OfGraph" (ConPos)) (variant "OfRootGraph" (ConPos)) (variant "OfRootKeys" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Question")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OfModule") (PCon "OfModule")) () (EVar "True")) (arm (PTuple (PCon "OfGraph") (PCon "OfGraph")) () (EVar "True")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfRootGraph")) () (EVar "True")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfRootKeys")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Question")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OfModule") (PCon "OfModule")) () (EVar "Eq")) (arm (PTuple (PCon "OfModule") (PCon "OfGraph")) () (EVar "Lt")) (arm (PTuple (PCon "OfModule") (PCon "OfRootGraph")) () (EVar "Lt")) (arm (PTuple (PCon "OfModule") (PCon "OfRootKeys")) () (EVar "Lt")) (arm (PTuple (PCon "OfGraph") (PCon "OfModule")) () (EVar "Gt")) (arm (PTuple (PCon "OfGraph") (PCon "OfGraph")) () (EVar "Eq")) (arm (PTuple (PCon "OfGraph") (PCon "OfRootGraph")) () (EVar "Lt")) (arm (PTuple (PCon "OfGraph") (PCon "OfRootKeys")) () (EVar "Lt")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfModule")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfGraph")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfRootGraph")) () (EVar "Eq")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfRootKeys")) () (EVar "Lt")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfModule")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfGraph")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfRootGraph")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfRootKeys")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Question")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OfModule") () (ELit (LString "OfModule"))) (arm (PCon "OfGraph") () (ELit (LString "OfGraph"))) (arm (PCon "OfRootGraph") () (ELit (LString "OfRootGraph"))) (arm (PCon "OfRootKeys") () (ELit (LString "OfRootKeys")))))))
(DTypeSig false "questionOf" (TyFun (TyCon "Owner") (TyCon "Question")))
(DFunDef false "questionOf" ((PCon "OwnerDoc" PWild)) (EVar "OfModule"))
(DFunDef false "questionOf" ((PCon "OwnerProject" PWild)) (EVar "OfGraph"))
(DFunDef false "questionOf" ((PCon "OwnerRootGraph" PWild)) (EVar "OfRootGraph"))
(DFunDef false "questionOf" ((PCon "OwnerRootKeys" PWild)) (EVar "OfRootKeys"))
(DData Abstract "Ledger" () ((variant "Ledger" (ConNamed (field "lgTurn" (TyCon "Int")) (field "lgOwners" (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) (field "lgStated" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag")))))) (field "lgShown" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (field "lgHomes" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")))))) ())
(DTypeSig true "emptyLedger" (TyCon "Ledger"))
(DFunDef false "emptyLedger" () (ERecordCreate "Ledger" ((fa "lgTurn" (ELit (LInt 0))) (fa "lgOwners" (EApp (EVar "M.fromList") (EListLit))) (fa "lgStated" (EApp (EVar "M.fromList") (EListLit))) (fa "lgShown" (EApp (EVar "M.fromList") (EListLit))) (fa "lgHomes" (EApp (EVar "M.fromList") (EListLit))))))
(DTypeSig true "homing" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ledger") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Ledger"))))))
(DFunDef false "homing" ((PVar "uri") (PVar "dir") (PVar "ledger")) (EBlock (DoLet false false (PVar "left") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "uri")) (EFieldAccess (EVar "ledger") "lgHomes"))) (ELam ((PVar "home")) (EIf (EBinOp "==" (EVar "home") (EVar "dir")) (EVar "None") (EApp (EVar "Some") (EVar "home")))))) (DoExpr (ETuple (EVar "left") (ERecordUpdate (EVar "ledger") ((fa "lgHomes" (EApp (EApp (EApp (EVar "M.insert") (EVar "uri")) (EVar "dir")) (EFieldAccess (EVar "ledger") "lgHomes")))))))))
(DTypeSig true "withOwned" (TyFun (TyCon "Owner") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "Ledger") (TyCon "Ledger")))))
(DFunDef false "withOwned" ((PVar "owner") (PVar "files") (PVar "ledger")) (EBlock (DoLet false false (PVar "turn") (EBinOp "+" (EFieldAccess (EVar "ledger") "lgTurn") (ELit (LInt 1)))) (DoLet false false (PVar "stated") (EApp (EVar "mergePaths") (EVar "files"))) (DoLet false false (PVar "statedPaths") (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "stated")))) (DoLet false false (PVar "left") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "ownedFiles") (EVar "owner")) (EVar "ledger")) (EApp (EVar "map") (EVar "fst"))) (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "path")) (EVar "statedPaths"))))))) (DoLet false false (PVar "restated") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "path") (PVar "ds"))) (EApp (EApp (EApp (EApp (EApp (EVar "stating") (EVar "owner")) (EVar "turn")) (EVar "path")) (EVar "ds")) (EVar "acc")))) (EFieldAccess (EVar "ledger") "lgStated")) (EVar "stated"))) (DoExpr (ERecordUpdate (EVar "ledger") ((fa "lgTurn" (EVar "turn")) (fa "lgOwners" (EApp (EApp (EApp (EVar "M.insert") (EVar "owner")) (ETuple (EVar "turn") (EVar "stated"))) (EFieldAccess (EVar "ledger") "lgOwners"))) (fa "lgStated" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "path")) (EApp (EApp (EApp (EVar "retracting") (EVar "owner")) (EVar "path")) (EVar "acc")))) (EVar "restated")) (EVar "left"))))))))
(DTypeSig true "closing" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Ledger") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Ledger"))))))
(DFunDef false "closing" ((PVar "uri") (PVar "opens") (PVar "ledger")) (EBlock (DoLet false false (PVar "owner") (EApp (EVar "OwnerDoc") (EVar "uri"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "ownedFiles") (EVar "owner")) (EVar "ledger")))) (DoLet false false (PVar "after") (ERecordUpdate (EVar "ledger") ((fa "lgOwners" (EApp (EApp (EVar "M.delete") (EVar "owner")) (EFieldAccess (EVar "ledger") "lgOwners"))) (fa "lgStated" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "path")) (EApp (EApp (EApp (EVar "retracting") (EVar "owner")) (EVar "path")) (EVar "acc")))) (EFieldAccess (EVar "ledger") "lgStated")) (EVar "files")))))) (DoLet false false (PVar "open") (EApp (EApp (EVar "M.groupOn") (EVar "fst")) (EVar "opens"))) (DoLet false false (PVar "looked") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "holding")) (EApp (EApp (EApp (EApp (EVar "publishedAt") (EVar "open")) (EVar "after")) (EVar "False")) (EVar "path"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "u") PWild)) (EBinOp "==" (EVar "u") (EVar "uri")))) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EFieldAccess (EVar "ledger") "lgShown")))) (DoExpr (ETuple (EVar "path") (ETuple (EApp (EApp (EVar "notUnder") (EVar "uri")) (EVar "out")) (EBinOp "++" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EVar "holding")) (EVar "kept")))))))) (EVar "files"))) (DoExpr (EApp (EApp (EVar "recorded") (EVar "looked")) (EVar "after")))))
(DTypeSig true "readersOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ledger") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readersOf" ((PVar "uri") (PVar "path") (PVar "open") (PVar "ledger")) (EBlock (DoLet false false (PVar "statements") (EApp (EApp (EApp (EVar "M.getOr") (EApp (EVar "M.fromList") (EListLit))) (EVar "path")) (EFieldAccess (EVar "ledger") "lgStated"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EBinOp "&&" (EBinOp "/=" (EVar "u") (EVar "uri")) (EApp (EApp (EVar "M.has") (EApp (EVar "OwnerDoc") (EVar "u"))) (EVar "statements"))))) (EVar "open")))))
(DTypeSig false "notUnder" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "notUnder" ((PVar "uri") (PVar "xs")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "u") PWild)) (EBinOp "/=" (EVar "u") (EVar "uri")))) (EVar "xs")))
(DTypeSig false "ownedFiles" (TyFun (TyCon "Owner") (TyFun (TyCon "Ledger") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "ownedFiles" ((PVar "owner") (PVar "ledger")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "M.getOr") (ETuple (ELit (LInt 0)) (EListLit))) (EVar "owner")) (EFieldAccess (EVar "ledger") "lgOwners"))))
(DTypeSig false "stating" (TyFun (TyCon "Owner") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag")))))))))))
(DFunDef false "stating" ((PVar "owner") (PVar "turn") (PVar "path") (PVar "ds") (PVar "stated")) (EBlock (DoLet false false (PVar "statements") (EApp (EApp (EApp (EVar "M.getOr") (EApp (EVar "M.fromList") (EListLit))) (EVar "path")) (EVar "stated"))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EVar "path")) (EApp (EApp (EApp (EVar "M.insert") (EVar "owner")) (ETuple (EVar "turn") (EVar "ds"))) (EVar "statements"))) (EVar "stated")))))
(DTypeSig false "retracting" (TyFun (TyCon "Owner") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "retracting" ((PVar "owner") (PVar "path") (PVar "stated")) (EBlock (DoLet false false (PVar "statements") (EApp (EApp (EVar "M.delete") (EVar "owner")) (EApp (EApp (EApp (EVar "M.getOr") (EApp (EVar "M.fromList") (EListLit))) (EVar "path")) (EVar "stated")))) (DoExpr (EIf (EApp (EVar "M.isEmpty") (EVar "statements")) (EApp (EApp (EVar "M.delete") (EVar "path")) (EVar "stated")) (EApp (EApp (EApp (EVar "M.insert") (EVar "path")) (EVar "statements")) (EVar "stated"))))))
(DTypeSig true "shownTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ledger") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "shownTo" ((PVar "uri") (PVar "path") (PVar "ledger")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "uri")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EFieldAccess (EVar "ledger") "lgShown")))))
(DTypeSig false "mergePaths" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "mergePaths" ((PVar "files")) (EBlock (DoLet false false (PVar "byPath") (EApp (EApp (EVar "M.groupOn") (EVar "fst")) (EVar "files"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EVar "byPath")))))) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EVar "s"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "files")))))))
(DTypeSig true "publications" (TyFun (TyCon "Ledger") (TyFun (TyCon "Ledger") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Ledger"))))))
(DFunDef false "publications" ((PVar "before") (PVar "after") (PVar "opens")) (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "M.groupOn") (EVar "fst")) (EVar "opens"))) (DoLet false false (PVar "judged") (EBinOp "|>" (EBinOp "|>" (EApp (EVar "M.entries") (EFieldAccess (EVar "after") "lgOwners")) (EApp (EVar "filter") (ELam ((PVar "entry")) (EBinOp ">" (EApp (EVar "fst") (EApp (EVar "snd") (EVar "entry"))) (EFieldAccess (EVar "before") "lgTurn"))))) (EApp (EVar "sortOn") (ELam ((PVar "entry")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "entry"))))))) (DoLet false false (PVar "statements") (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EApp (EApp (EVar "map") (ELam ((PVar "file")) (ETuple (EApp (EVar "fst") (EVar "entry")) (EVar "file")))) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "entry")))))) (EVar "judged"))) (DoLet false false (PVar "loud") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "statements") (EApp (EVar "filter") (ELam ((PTuple (PVar "owner") (PTuple PWild (PVar "ds")))) (EBinOp "||" (EBinOp "==" (EApp (EVar "questionOf") (EVar "owner")) (EVar "OfModule")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "ds"))))))) (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "b")))))) (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EVar "s"))))) (DoLet false false (PVar "loudSet") (EApp (EVar "S.fromList") (EVar "loud"))) (DoLet false false (PVar "quiet") (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "b"))))) (EVar "statements")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "ownedFiles") (EApp (EVar "fst") (EVar "entry"))) (EVar "before"))))) (EVar "judged"))) (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "path")) (EVar "loudSet")))))) (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EVar "s"))))) (DoLet false false (PVar "looked") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EApp (EApp (EVar "publishedAt") (EVar "open")) (EVar "after")) (EVar "True")) (EVar "path"))))) (EVar "loud")) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EApp (EApp (EVar "publishedAt") (EVar "open")) (EVar "after")) (EVar "False")) (EVar "path"))))) (EVar "quiet")))) (DoExpr (EApp (EApp (EVar "recorded") (EVar "looked")) (EVar "after")))))
(DTypeSig false "recorded" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) (TyFun (TyCon "Ledger") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Ledger")))))
(DFunDef false "recorded" ((PVar "looked") (PVar "ledger")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "path") (PTuple PWild (PVar "holding")))) (EIf (EApp (EVar "isEmpty") (EVar "holding")) (EApp (EApp (EVar "M.delete") (EVar "path")) (EVar "acc")) (EApp (EApp (EApp (EVar "M.insert") (EVar "path")) (EVar "holding")) (EVar "acc"))))) (EFieldAccess (EVar "ledger") "lgShown")) (EVar "looked"))) (DoExpr (ETuple (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "b"))))) (EVar "looked")) (ERecordUpdate (EVar "ledger") ((fa "lgShown" (EVar "shown"))))))))
(DTypeSig false "publishedAt" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Ledger") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "publishedAt" ((PVar "open") (PVar "ledger") (PVar "restated") (PVar "path")) (EBlock (DoLet false false (PVar "uris") (EMatch (EApp (EApp (EVar "M.get") (EVar "path")) (EVar "open")) (arm (PCon "Some" (PVar "docs")) () (EApp (EApp (EVar "map") (EVar "snd")) (EVar "docs"))) (arm (PCon "None") () (EListLit (EApp (EVar "fileUri") (EVar "path")))))) (DoLet false false (PVar "held") (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EFieldAccess (EVar "ledger") "lgShown"))) (DoLet false false (PVar "showing") (EApp (EApp (EVar "map") (ELam ((PVar "uri")) (ETuple (EVar "uri") (EApp (EApp (EApp (EApp (EVar "shownAt") (EVar "open")) (EVar "ledger")) (EVar "path")) (EVar "uri"))))) (EVar "uris"))) (DoLet false false (PVar "changed") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "uri") (PVar "ds"))) (EBinOp "||" (EVar "restated") (EBinOp "/=" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "uri")) (EVar "held"))) (EVar "ds"))))) (EVar "showing"))) (DoLet false false (PVar "gone") (EBinOp "|>" (EBinOp "|>" (EVar "held") (EApp (EVar "filter") (ELam ((PTuple (PVar "uri") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "uri")) (EVar "uris")))))) (EApp (EVar "map") (ELam ((PTuple (PVar "uri") PWild)) (ETuple (EVar "uri") (EListLit)))))) (DoExpr (ETuple (EBinOp "++" (EVar "changed") (EVar "gone")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "ds"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "ds"))))) (EVar "showing"))))))
(DTypeSig false "shownAt" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Ledger") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "shownAt" ((PVar "open") (PVar "ledger") (PVar "path") (PVar "uri")) (EMatch (EApp (EApp (EVar "M.get") (EVar "path")) (EVar "open")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "path")) (EApp (EApp (EVar "ownedFiles") (EApp (EVar "OwnerDoc") (EVar "uri"))) (EVar "ledger"))))) (arm (PCon "None") () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "M.getOr") (EApp (EVar "M.fromList") (EListLit))) (EVar "path")) (EFieldAccess (EVar "ledger") "lgStated")) (EVar "M.entries")) (EApp (EVar "M.groupOn") (ELam ((PVar "statement")) (EApp (EVar "questionOf") (EApp (EVar "fst") (EVar "statement")))))) (EVar "M.entries")) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "question") (PVar "statements"))) (EApp (EApp (EVar "answerOf") (EVar "question")) (EVar "statements"))))))))
(DTypeSig false "answerOf" (TyFun (TyCon "Question") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "answerOf" ((PCon "OfRootGraph") (PVar "statements")) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "b"))))) (EVar "statements"))))
(DFunDef false "answerOf" ((PCon "OfModule") (PVar "statements")) (EApp (EVar "latestOf") (EVar "statements")))
(DFunDef false "answerOf" ((PCon "OfGraph") (PVar "statements")) (EApp (EVar "latestOf") (EVar "statements")))
(DFunDef false "answerOf" ((PCon "OfRootKeys") (PVar "statements")) (EApp (EVar "latestOf") (EVar "statements")))
(DTypeSig false "latestOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "latestOf" ((PVar "statements")) (EMatch (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "fst") (EApp (EVar "snd") (EVar "a")))) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "b")))))) (EVar "statements")) (arm (PCon "Some" (PTuple PWild (PTuple PWild (PVar "ds")))) () (EVar "ds")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "fileUri" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fileUri" ((PVar "path")) (EBinOp "++" (ELit (LString "file://")) (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "map") (EVar "encodeString")) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))))
(DTypeSig true "uriLocalPath" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "uriLocalPath" ((PVar "uri")) (EApp (EApp (EVar "map") (EVar "decodedOf")) (EApp (EVar "spelledPath") (EVar "uri"))))
(DTypeSig true "uriSpellings" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "uriSpellings" ((PVar "uri")) (EMatch (EApp (EVar "spelledPath") (EVar "uri")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "spelled")) () (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EVar "s"))) (EListLit (EApp (EVar "decodedOf") (EVar "spelled")) (EApp (EVar "spellingText") (EVar "spelled")))))))
(DData Private "PathSpelling" () ((variant "Plain" (ConPos (TyCon "String"))) (variant "Percent" (ConPos (TyCon "String")))) ())
(DTypeSig false "spelledPath" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "PathSpelling"))))
(DFunDef false "spelledPath" ((PVar "uri")) (EMatch (EApp (EVar "schemeOf") (EVar "uri")) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "Plain") (EVar "uri")))) (arm (PCon "Some" (PTuple (PVar "scheme") (PVar "rest"))) () (EIf (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EVar "scheme")) (ELit (LString "file"))) (EApp (EApp (EVar "map") (EVar "Percent")) (EApp (EVar "localPart") (EVar "rest"))) (EVar "None")))))
(DTypeSig false "decodedOf" (TyFun (TyCon "PathSpelling") (TyCon "String")))
(DFunDef false "decodedOf" ((PCon "Plain" (PVar "text"))) (EVar "text"))
(DFunDef false "decodedOf" ((PCon "Percent" (PVar "text"))) (EApp (EApp (EVar "resultOr") (EVar "text")) (EApp (EVar "decodeString") (EVar "text"))))
(DTypeSig false "spellingText" (TyFun (TyCon "PathSpelling") (TyCon "String")))
(DFunDef false "spellingText" ((PCon "Plain" (PVar "text"))) (EVar "text"))
(DFunDef false "spellingText" ((PCon "Percent" (PVar "text"))) (EVar "text"))
(DTypeSig false "localPart" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "localPart" ((PVar "whole")) (EApp (EVar "pathAfterAuthority") (EApp (EApp (EVar "beforeFirst") (ELit (LString "#"))) (EApp (EApp (EVar "beforeFirst") (ELit (LString "?"))) (EVar "whole")))))
(DTypeSig false "pathAfterAuthority" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pathAfterAuthority" ((PVar "rest")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "//"))) (EVar "rest")) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "rest")) (EApp (EVar "Some") (EVar "rest")) (EVar "None"))) (arm (PCon "Some" (PVar "authorityAndPath")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "authorityAndPath")) (arm (PCons (PVar "host") (PCons (PVar "segment") (PVar "more"))) ((GBool (EBinOp "||" (EBinOp "==" (EVar "host") (ELit (LString ""))) (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EVar "host")) (ELit (LString "localhost")))))) (EApp (EVar "Some") (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "join") (ELit (LString "/"))) (EBinOp "::" (EVar "segment") (EVar "more")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "beforeFirst" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "beforeFirst" ((PVar "mark") (PVar "s")) (EMatch (EApp (EApp (EVar "split") (EVar "mark")) (EVar "s")) (arm (PCons (PVar "before") PWild) () (EVar "before")) (arm (PList) () (EVar "s"))))
(DTypeSig false "schemeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "schemeOf" ((PVar "uri")) (EMatch (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "uri")) (arm (PCons (PVar "scheme") (PCons (PVar "next") (PVar "more"))) ((GBool (EApp (EVar "isScheme") (EVar "scheme")))) (EApp (EVar "Some") (ETuple (EVar "scheme") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EBinOp "::" (EVar "next") (EVar "more")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isScheme" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScheme" ((PVar "s")) (EMatch (EApp (EVar "nextChar") (EApp (EVar "startCursor") (EVar "s"))) (arm (PCon "Some" (PTuple (PVar "first") PWild)) () (EBinOp "&&" (EApp (EVar "isAlphaAscii") (EVar "first")) (EApp (EApp (EVar "all") (EVar "isSchemeChar")) (EApp (EVar "toChars") (EVar "s"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isSchemeChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSchemeChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "+")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "maximumBy" false) (mem "uniqueBy" false) (mem "sortOn" false))))
(DUse false (UseGroup ("percent") ((mem "decodeString" false) (mem "encodeString" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "stripPrefix" false) (mem "startsWith" false) (mem "equalsIgnoreCaseAscii" false) (mem "toChars" false) (mem "startCursor" false) (mem "nextChar" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isAlphaNumAscii" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedupBy" false))))
(DData Public "Owner" () ((variant "OwnerDoc" (ConPos (TyCon "String"))) (variant "OwnerProject" (ConPos (TyCon "String"))) (variant "OwnerRootGraph" (ConPos (TyCon "String"))) (variant "OwnerRootKeys" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Owner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Owner")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerDoc" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerProject" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnerRootGraph" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerDoc" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerProject" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerRootGraph" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "OwnerRootKeys" (PVar "$der$a0")) (PCon "OwnerRootKeys" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Owner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnerDoc" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerDoc ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerProject" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerProject ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerRootGraph" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerRootGraph ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnerRootKeys" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnerRootKeys ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "projectOwners" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Owner"))))
(DFunDef false "projectOwners" ((PVar "dir")) (EListLit (EApp (EVar "OwnerProject") (EVar "dir")) (EApp (EVar "OwnerRootGraph") (EVar "dir")) (EApp (EVar "OwnerRootKeys") (EVar "dir"))))
(DData Private "Question" () ((variant "OfModule" (ConPos)) (variant "OfGraph" (ConPos)) (variant "OfRootGraph" (ConPos)) (variant "OfRootKeys" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Question")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OfModule") (PCon "OfModule")) () (EVar "True")) (arm (PTuple (PCon "OfGraph") (PCon "OfGraph")) () (EVar "True")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfRootGraph")) () (EVar "True")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfRootKeys")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Question")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OfModule") (PCon "OfModule")) () (EVar "Eq")) (arm (PTuple (PCon "OfModule") (PCon "OfGraph")) () (EVar "Lt")) (arm (PTuple (PCon "OfModule") (PCon "OfRootGraph")) () (EVar "Lt")) (arm (PTuple (PCon "OfModule") (PCon "OfRootKeys")) () (EVar "Lt")) (arm (PTuple (PCon "OfGraph") (PCon "OfModule")) () (EVar "Gt")) (arm (PTuple (PCon "OfGraph") (PCon "OfGraph")) () (EVar "Eq")) (arm (PTuple (PCon "OfGraph") (PCon "OfRootGraph")) () (EVar "Lt")) (arm (PTuple (PCon "OfGraph") (PCon "OfRootKeys")) () (EVar "Lt")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfModule")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfGraph")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfRootGraph")) () (EVar "Eq")) (arm (PTuple (PCon "OfRootGraph") (PCon "OfRootKeys")) () (EVar "Lt")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfModule")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfGraph")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfRootGraph")) () (EVar "Gt")) (arm (PTuple (PCon "OfRootKeys") (PCon "OfRootKeys")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Question")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OfModule") () (ELit (LString "OfModule"))) (arm (PCon "OfGraph") () (ELit (LString "OfGraph"))) (arm (PCon "OfRootGraph") () (ELit (LString "OfRootGraph"))) (arm (PCon "OfRootKeys") () (ELit (LString "OfRootKeys")))))))
(DTypeSig false "questionOf" (TyFun (TyCon "Owner") (TyCon "Question")))
(DFunDef false "questionOf" ((PCon "OwnerDoc" PWild)) (EVar "OfModule"))
(DFunDef false "questionOf" ((PCon "OwnerProject" PWild)) (EVar "OfGraph"))
(DFunDef false "questionOf" ((PCon "OwnerRootGraph" PWild)) (EVar "OfRootGraph"))
(DFunDef false "questionOf" ((PCon "OwnerRootKeys" PWild)) (EVar "OfRootKeys"))
(DData Abstract "Ledger" () ((variant "Ledger" (ConNamed (field "lgTurn" (TyCon "Int")) (field "lgOwners" (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) (field "lgStated" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag")))))) (field "lgShown" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))) (field "lgHomes" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")))))) ())
(DTypeSig true "emptyLedger" (TyCon "Ledger"))
(DFunDef false "emptyLedger" () (ERecordCreate "Ledger" ((fa "lgTurn" (ELit (LInt 0))) (fa "lgOwners" (EApp (EVar "M.fromList") (EListLit))) (fa "lgStated" (EApp (EVar "M.fromList") (EListLit))) (fa "lgShown" (EApp (EVar "M.fromList") (EListLit))) (fa "lgHomes" (EApp (EVar "M.fromList") (EListLit))))))
(DTypeSig true "homing" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ledger") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Ledger"))))))
(DFunDef false "homing" ((PVar "uri") (PVar "dir") (PVar "ledger")) (EBlock (DoLet false false (PVar "left") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "uri")) (EFieldAccess (EVar "ledger") "lgHomes"))) (ELam ((PVar "home")) (EIf (EBinOp "==" (EVar "home") (EVar "dir")) (EVar "None") (EApp (EVar "Some") (EVar "home")))))) (DoExpr (ETuple (EVar "left") (ERecordUpdate (EVar "ledger") ((fa "lgHomes" (EApp (EApp (EApp (EVar "M.insert") (EVar "uri")) (EVar "dir")) (EFieldAccess (EVar "ledger") "lgHomes")))))))))
(DTypeSig true "withOwned" (TyFun (TyCon "Owner") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "Ledger") (TyCon "Ledger")))))
(DFunDef false "withOwned" ((PVar "owner") (PVar "files") (PVar "ledger")) (EBlock (DoLet false false (PVar "turn") (EBinOp "+" (EFieldAccess (EVar "ledger") "lgTurn") (ELit (LInt 1)))) (DoLet false false (PVar "stated") (EApp (EVar "mergePaths") (EVar "files"))) (DoLet false false (PVar "statedPaths") (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "stated")))) (DoLet false false (PVar "left") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "ownedFiles") (EVar "owner")) (EVar "ledger")) (EApp (EMethodRef "map") (EVar "fst"))) (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "path")) (EVar "statedPaths"))))))) (DoLet false false (PVar "restated") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "path") (PVar "ds"))) (EApp (EApp (EApp (EApp (EApp (EVar "stating") (EVar "owner")) (EVar "turn")) (EVar "path")) (EVar "ds")) (EVar "acc")))) (EFieldAccess (EVar "ledger") "lgStated")) (EVar "stated"))) (DoExpr (ERecordUpdate (EVar "ledger") ((fa "lgTurn" (EVar "turn")) (fa "lgOwners" (EApp (EApp (EApp (EVar "M.insert") (EVar "owner")) (ETuple (EVar "turn") (EVar "stated"))) (EFieldAccess (EVar "ledger") "lgOwners"))) (fa "lgStated" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "path")) (EApp (EApp (EApp (EVar "retracting") (EVar "owner")) (EVar "path")) (EVar "acc")))) (EVar "restated")) (EVar "left"))))))))
(DTypeSig true "closing" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Ledger") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Ledger"))))))
(DFunDef false "closing" ((PVar "uri") (PVar "opens") (PVar "ledger")) (EBlock (DoLet false false (PVar "owner") (EApp (EVar "OwnerDoc") (EVar "uri"))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "ownedFiles") (EVar "owner")) (EVar "ledger")))) (DoLet false false (PVar "after") (ERecordUpdate (EVar "ledger") ((fa "lgOwners" (EApp (EApp (EVar "M.delete") (EVar "owner")) (EFieldAccess (EVar "ledger") "lgOwners"))) (fa "lgStated" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "path")) (EApp (EApp (EApp (EVar "retracting") (EVar "owner")) (EVar "path")) (EVar "acc")))) (EFieldAccess (EVar "ledger") "lgStated")) (EVar "files")))))) (DoLet false false (PVar "open") (EApp (EApp (EVar "M.groupOn") (EVar "fst")) (EVar "opens"))) (DoLet false false (PVar "looked") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "holding")) (EApp (EApp (EApp (EApp (EVar "publishedAt") (EVar "open")) (EVar "after")) (EVar "False")) (EVar "path"))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "u") PWild)) (EBinOp "==" (EVar "u") (EVar "uri")))) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EFieldAccess (EVar "ledger") "lgShown")))) (DoExpr (ETuple (EVar "path") (ETuple (EApp (EApp (EVar "notUnder") (EVar "uri")) (EVar "out")) (EBinOp "++" (EApp (EApp (EVar "notUnder") (EVar "uri")) (EVar "holding")) (EVar "kept")))))))) (EVar "files"))) (DoExpr (EApp (EApp (EVar "recorded") (EVar "looked")) (EVar "after")))))
(DTypeSig true "readersOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ledger") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readersOf" ((PVar "uri") (PVar "path") (PVar "open") (PVar "ledger")) (EBlock (DoLet false false (PVar "statements") (EApp (EApp (EApp (EVar "M.getOr") (EApp (EVar "M.fromList") (EListLit))) (EVar "path")) (EFieldAccess (EVar "ledger") "lgStated"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EBinOp "&&" (EBinOp "/=" (EVar "u") (EVar "uri")) (EApp (EApp (EVar "M.has") (EApp (EVar "OwnerDoc") (EVar "u"))) (EVar "statements"))))) (EVar "open")))))
(DTypeSig false "notUnder" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "notUnder" ((PVar "uri") (PVar "xs")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "u") PWild)) (EBinOp "/=" (EVar "u") (EVar "uri")))) (EVar "xs")))
(DTypeSig false "ownedFiles" (TyFun (TyCon "Owner") (TyFun (TyCon "Ledger") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "ownedFiles" ((PVar "owner") (PVar "ledger")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "M.getOr") (ETuple (ELit (LInt 0)) (EListLit))) (EVar "owner")) (EFieldAccess (EVar "ledger") "lgOwners"))))
(DTypeSig false "stating" (TyFun (TyCon "Owner") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag")))))))))))
(DFunDef false "stating" ((PVar "owner") (PVar "turn") (PVar "path") (PVar "ds") (PVar "stated")) (EBlock (DoLet false false (PVar "statements") (EApp (EApp (EApp (EVar "M.getOr") (EApp (EVar "M.fromList") (EListLit))) (EVar "path")) (EVar "stated"))) (DoExpr (EApp (EApp (EApp (EVar "M.insert") (EVar "path")) (EApp (EApp (EApp (EVar "M.insert") (EVar "owner")) (ETuple (EVar "turn") (EVar "ds"))) (EVar "statements"))) (EVar "stated")))))
(DTypeSig false "retracting" (TyFun (TyCon "Owner") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Owner")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag")))))))))
(DFunDef false "retracting" ((PVar "owner") (PVar "path") (PVar "stated")) (EBlock (DoLet false false (PVar "statements") (EApp (EApp (EVar "M.delete") (EVar "owner")) (EApp (EApp (EApp (EVar "M.getOr") (EApp (EVar "M.fromList") (EListLit))) (EVar "path")) (EVar "stated")))) (DoExpr (EIf (EApp (EVar "M.isEmpty") (EVar "statements")) (EApp (EApp (EVar "M.delete") (EVar "path")) (EVar "stated")) (EApp (EApp (EApp (EVar "M.insert") (EVar "path")) (EVar "statements")) (EVar "stated"))))))
(DTypeSig true "shownTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ledger") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "shownTo" ((PVar "uri") (PVar "path") (PVar "ledger")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "uri")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EFieldAccess (EVar "ledger") "lgShown")))))
(DTypeSig false "mergePaths" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "mergePaths" ((PVar "files")) (EBlock (DoLet false false (PVar "byPath") (EApp (EApp (EVar "M.groupOn") (EVar "fst")) (EVar "files"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EVar "byPath")))))) (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EVar "s"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "files")))))))
(DTypeSig true "publications" (TyFun (TyCon "Ledger") (TyFun (TyCon "Ledger") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Ledger"))))))
(DFunDef false "publications" ((PVar "before") (PVar "after") (PVar "opens")) (EBlock (DoLet false false (PVar "open") (EApp (EApp (EVar "M.groupOn") (EVar "fst")) (EVar "opens"))) (DoLet false false (PVar "judged") (EBinOp "|>" (EBinOp "|>" (EApp (EVar "M.entries") (EFieldAccess (EVar "after") "lgOwners")) (EApp (EMethodRef "filter") (ELam ((PVar "entry")) (EBinOp ">" (EApp (EVar "fst") (EApp (EVar "snd") (EVar "entry"))) (EFieldAccess (EVar "before") "lgTurn"))))) (EApp (EVar "sortOn") (ELam ((PVar "entry")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "entry"))))))) (DoLet false false (PVar "statements") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "file")) (ETuple (EApp (EVar "fst") (EVar "entry")) (EVar "file")))) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "entry")))))) (EVar "judged"))) (DoLet false false (PVar "loud") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "statements") (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "owner") (PTuple PWild (PVar "ds")))) (EBinOp "||" (EBinOp "==" (EApp (EVar "questionOf") (EVar "owner")) (EVar "OfModule")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "ds"))))))) (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "b")))))) (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EVar "s"))))) (DoLet false false (PVar "loudSet") (EApp (EVar "S.fromList") (EVar "loud"))) (DoLet false false (PVar "quiet") (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "b"))))) (EVar "statements")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "ownedFiles") (EApp (EVar "fst") (EVar "entry"))) (EVar "before"))))) (EVar "judged"))) (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "path")) (EVar "loudSet")))))) (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EVar "s"))))) (DoLet false false (PVar "looked") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EApp (EApp (EVar "publishedAt") (EVar "open")) (EVar "after")) (EVar "True")) (EVar "path"))))) (EVar "loud")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EApp (EApp (EVar "publishedAt") (EVar "open")) (EVar "after")) (EVar "False")) (EVar "path"))))) (EVar "quiet")))) (DoExpr (EApp (EApp (EVar "recorded") (EVar "looked")) (EVar "after")))))
(DTypeSig false "recorded" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) (TyFun (TyCon "Ledger") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Ledger")))))
(DFunDef false "recorded" ((PVar "looked") (PVar "ledger")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "path") (PTuple PWild (PVar "holding")))) (EIf (EApp (EMethodRef "isEmpty") (EVar "holding")) (EApp (EApp (EVar "M.delete") (EVar "path")) (EVar "acc")) (EApp (EApp (EApp (EVar "M.insert") (EVar "path")) (EVar "holding")) (EVar "acc"))))) (EFieldAccess (EVar "ledger") "lgShown")) (EVar "looked"))) (DoExpr (ETuple (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "b"))))) (EVar "looked")) (ERecordUpdate (EVar "ledger") ((fa "lgShown" (EVar "shown"))))))))
(DTypeSig false "publishedAt" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Ledger") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "publishedAt" ((PVar "open") (PVar "ledger") (PVar "restated") (PVar "path")) (EBlock (DoLet false false (PVar "uris") (EMatch (EApp (EApp (EVar "M.get") (EVar "path")) (EVar "open")) (arm (PCon "Some" (PVar "docs")) () (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "docs"))) (arm (PCon "None") () (EListLit (EApp (EVar "fileUri") (EVar "path")))))) (DoLet false false (PVar "held") (EApp (EApp (EApp (EVar "M.getOr") (EListLit)) (EVar "path")) (EFieldAccess (EVar "ledger") "lgShown"))) (DoLet false false (PVar "showing") (EApp (EApp (EMethodRef "map") (ELam ((PVar "uri")) (ETuple (EVar "uri") (EApp (EApp (EApp (EApp (EVar "shownAt") (EVar "open")) (EVar "ledger")) (EVar "path")) (EVar "uri"))))) (EVar "uris"))) (DoLet false false (PVar "changed") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "uri") (PVar "ds"))) (EBinOp "||" (EVar "restated") (EBinOp "/=" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "uri")) (EVar "held"))) (EVar "ds"))))) (EVar "showing"))) (DoLet false false (PVar "gone") (EBinOp "|>" (EBinOp "|>" (EVar "held") (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "uri") PWild)) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "uri")) (EVar "uris")))))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "uri") PWild)) (ETuple (EVar "uri") (EListLit)))))) (DoExpr (ETuple (EBinOp "++" (EVar "changed") (EVar "gone")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "ds"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "ds"))))) (EVar "showing"))))))
(DTypeSig false "shownAt" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyCon "Ledger") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))))))
(DFunDef false "shownAt" ((PVar "open") (PVar "ledger") (PVar "path") (PVar "uri")) (EMatch (EApp (EApp (EVar "M.get") (EVar "path")) (EVar "open")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "path")) (EApp (EApp (EVar "ownedFiles") (EApp (EVar "OwnerDoc") (EVar "uri"))) (EVar "ledger"))))) (arm (PCon "None") () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "M.getOr") (EApp (EVar "M.fromList") (EListLit))) (EVar "path")) (EFieldAccess (EVar "ledger") "lgStated")) (EVar "M.entries")) (EApp (EVar "M.groupOn") (ELam ((PVar "statement")) (EApp (EVar "questionOf") (EApp (EVar "fst") (EVar "statement")))))) (EVar "M.entries")) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "question") (PVar "statements"))) (EApp (EApp (EVar "answerOf") (EVar "question")) (EVar "statements"))))))))
(DTypeSig false "answerOf" (TyFun (TyCon "Question") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyCon "List") (TyCon "Diag")))))
(DFunDef false "answerOf" ((PCon "OfRootGraph") (PVar "statements")) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "b"))))) (EVar "statements"))))
(DFunDef false "answerOf" ((PCon "OfModule") (PVar "statements")) (EApp (EVar "latestOf") (EVar "statements")))
(DFunDef false "answerOf" ((PCon "OfGraph") (PVar "statements")) (EApp (EVar "latestOf") (EVar "statements")))
(DFunDef false "answerOf" ((PCon "OfRootKeys") (PVar "statements")) (EApp (EVar "latestOf") (EVar "statements")))
(DTypeSig false "latestOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Owner") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Diag"))))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "latestOf" ((PVar "statements")) (EMatch (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "fst") (EApp (EVar "snd") (EVar "a")))) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "b")))))) (EVar "statements")) (arm (PCon "Some" (PTuple PWild (PTuple PWild (PVar "ds")))) () (EVar "ds")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "fileUri" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fileUri" ((PVar "path")) (EBinOp "++" (ELit (LString "file://")) (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EMethodRef "map") (EVar "encodeString")) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))))
(DTypeSig true "uriLocalPath" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "uriLocalPath" ((PVar "uri")) (EApp (EApp (EMethodRef "map") (EVar "decodedOf")) (EApp (EVar "spelledPath") (EVar "uri"))))
(DTypeSig true "uriSpellings" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "uriSpellings" ((PVar "uri")) (EMatch (EApp (EVar "spelledPath") (EVar "uri")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "spelled")) () (EApp (EApp (EVar "dedupBy") (ELam ((PVar "s")) (EVar "s"))) (EListLit (EApp (EVar "decodedOf") (EVar "spelled")) (EApp (EVar "spellingText") (EVar "spelled")))))))
(DData Private "PathSpelling" () ((variant "Plain" (ConPos (TyCon "String"))) (variant "Percent" (ConPos (TyCon "String")))) ())
(DTypeSig false "spelledPath" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "PathSpelling"))))
(DFunDef false "spelledPath" ((PVar "uri")) (EMatch (EApp (EVar "schemeOf") (EVar "uri")) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "Plain") (EVar "uri")))) (arm (PCon "Some" (PTuple (PVar "scheme") (PVar "rest"))) () (EIf (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EVar "scheme")) (ELit (LString "file"))) (EApp (EApp (EMethodRef "map") (EVar "Percent")) (EApp (EVar "localPart") (EVar "rest"))) (EVar "None")))))
(DTypeSig false "decodedOf" (TyFun (TyCon "PathSpelling") (TyCon "String")))
(DFunDef false "decodedOf" ((PCon "Plain" (PVar "text"))) (EVar "text"))
(DFunDef false "decodedOf" ((PCon "Percent" (PVar "text"))) (EApp (EApp (EVar "resultOr") (EVar "text")) (EApp (EVar "decodeString") (EVar "text"))))
(DTypeSig false "spellingText" (TyFun (TyCon "PathSpelling") (TyCon "String")))
(DFunDef false "spellingText" ((PCon "Plain" (PVar "text"))) (EVar "text"))
(DFunDef false "spellingText" ((PCon "Percent" (PVar "text"))) (EVar "text"))
(DTypeSig false "localPart" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "localPart" ((PVar "whole")) (EApp (EVar "pathAfterAuthority") (EApp (EApp (EVar "beforeFirst") (ELit (LString "#"))) (EApp (EApp (EVar "beforeFirst") (ELit (LString "?"))) (EVar "whole")))))
(DTypeSig false "pathAfterAuthority" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "pathAfterAuthority" ((PVar "rest")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "//"))) (EVar "rest")) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "rest")) (EApp (EVar "Some") (EVar "rest")) (EVar "None"))) (arm (PCon "Some" (PVar "authorityAndPath")) () (EMatch (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "authorityAndPath")) (arm (PCons (PVar "host") (PCons (PVar "segment") (PVar "more"))) ((GBool (EBinOp "||" (EBinOp "==" (EVar "host") (ELit (LString ""))) (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EVar "host")) (ELit (LString "localhost")))))) (EApp (EVar "Some") (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "join") (ELit (LString "/"))) (EBinOp "::" (EVar "segment") (EVar "more")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "beforeFirst" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "beforeFirst" ((PVar "mark") (PVar "s")) (EMatch (EApp (EApp (EVar "split") (EVar "mark")) (EVar "s")) (arm (PCons (PVar "before") PWild) () (EVar "before")) (arm (PList) () (EVar "s"))))
(DTypeSig false "schemeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "schemeOf" ((PVar "uri")) (EMatch (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "uri")) (arm (PCons (PVar "scheme") (PCons (PVar "next") (PVar "more"))) ((GBool (EApp (EVar "isScheme") (EVar "scheme")))) (EApp (EVar "Some") (ETuple (EVar "scheme") (EApp (EApp (EVar "join") (ELit (LString ":"))) (EBinOp "::" (EVar "next") (EVar "more")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isScheme" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isScheme" ((PVar "s")) (EMatch (EApp (EVar "nextChar") (EApp (EVar "startCursor") (EVar "s"))) (arm (PCon "Some" (PTuple (PVar "first") PWild)) () (EBinOp "&&" (EApp (EVar "isAlphaAscii") (EVar "first")) (EApp (EApp (EDictApp "all") (EVar "isSchemeChar")) (EApp (EVar "toChars") (EVar "s"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isSchemeChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSchemeChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "+")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
