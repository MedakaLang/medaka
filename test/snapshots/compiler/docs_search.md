# META
source_lines=595
stages=DESUGAR,MARK
# SOURCE
{- | Finding the documentation entry that answers a question.

   A search puts each entry it finds in the best of a few classes: the exact
   name before another language's name for it, that before a near spelling, that
   before a name made of the query's words, and that before a text that has
   them. Inside a class the entry matching rarer words comes first. The order is
   total, so the same catalog and query always give the same pages.

   Words such as `a` and `the` are passed over. In a query like `string to int`
   the signatures say which functions go that way. -}

import array.{eachWithIndex}
import char.{isDigit, isLowerAscii, isUpperAscii}
import tools.docs_catalog.{Catalog(..), DocEntry(..), DocKind(..), kindLabel}
import hash_map.{HashMap}
import hash_map as H
import hash_set as HS
import int as Int
import list.{drop, head, last, reverse, somes, sort, sortOn, span, take, unique}
import map as M
import string as Str

{- | What to look for. An empty `kinds` means any kind. `after` is the `next`
   of the page before. -}
public export data Query = Query {
  text : String,
  kinds : List DocKind,
  module_ : Option String,
  limit : Int,
  after : Option String,
} deriving (Eq, Debug)

{- | Why an entry was found, best first. `ForeignName` is what another language
   calls it, and `NearName` a name a slip or two away from the query. -}
public export data Matched =
  | Exact
  | ForeignName String
  | NearName
  | InName
  | InSummary
  | InText
  deriving (Eq, Ord, Debug)

{- | An entry that was found. `words` is how many of the query's words, as
   `askedWords` counts them, it has anywhere. -}
public export data Hit = Hit {
  entry : DocEntry,
  matched : Matched,
  words : Int,
} deriving (Eq, Debug)

{- | Part of what a query finds. `total` counts all of it, and `next` asks for
   the page after this one. -}
public export data Page = Page {
  hits : List Hit,
  total : Int,
  next : Option String,
} deriving (Eq, Debug)

{- | Why a query has no answer. -}
public export data SearchError =
  | EmptyQuery
  | LimitOutOfRange
  -- | The documentation is not the one the continuation was given for.
  | StaleContinuation
  -- | The continuation was given for another query, or never given.
  | ForeignContinuation
  deriving (Eq, Debug)

export impl Display SearchError where
  display EmptyQuery = "the query is empty"
  display LimitOutOfRange =
    "`limit` must be from 1 to \{intToString largestPage}"
  display StaleContinuation =
    "stale-continuation: the documentation has changed since that page; search again without `after`"
  display ForeignContinuation =
    "`after` is not a continuation of this query; search again without it"

{- | The most hits a page may have. -}
export
largestPage : Int
largestPage = 50

-- # The index

{- | A catalog prepared for searching. -}
export data Index = Index {
  digest : String,
  size : Int,
  entries : Array DocEntry,
  -- For each entry, how many words its name has, not counting passing words.
  nameWords : Array Int,
  -- For each name, in every form a query may write it, the entries it names.
  names : HashMap String (List (Int, Matched)),
  -- For each word, the entries that have it and the best place each has it in.
  places : HashMap String (List (Int, Field)),
}

-- Where in an entry a word is.
data Field = Name | Module | Alias | Summary | Body deriving (Eq, Debug)

-- A module named after a word is about it, which says more than one name that
-- has the word in it.
weightOf : Field -> Float
weightOf Module = 4.5
weightOf Name = 4.0
weightOf Alias = 3.0
weightOf Summary = 2.0
weightOf Body = 1.0

{- | Prepares a catalog. -}
export
newIndex : Catalog -> Index
newIndex catalog =
  let entries = arrayFromList catalog.entries
  let names = H.new ()
  let places = H.new ()
  eachWithIndex
    (i e =>
      each
        ((name, matched) => H.insertWithInPlace (++) name [(i, matched)] names)
        (namesOf e)
      record places i e)
    entries
  Index {
    digest = catalog.digest,
    size = arrayLength entries,
    entries = entries,
    nameWords = map (e => length (askedWords e.name)) entries,
    names = names,
    places = places,
  }

record : HashMap String (List (Int, Field)) -> Int -> DocEntry -> Unit
record places i e =
  let seen = H.new ()
  let note field words =
    each
      (word =>
        if not (H.has word seen) then
          H.insertInPlace word () seen
          H.insertWithInPlace (++) word [(i, field)] places)
      words
  note Name (joined e.name :: termsOf e.name)
  note Module (option [] moduleTerms e.module_)
  note Alias (flatMap (name => joined name :: termsOf name) e.aliases)
  note Summary (termsOf e.summary)
  note Body (termsOf "\{optionOr "" e.signature}\n\{e.body}")

-- The prelude's own modules say where a name is, not what it is about.
moduleTerms : String -> List String
moduleTerms module_ =
  if elem module_ ["core", "runtime"] then
    []
  else
    joined (optionOr module_ (last (Str.split "." module_))) :: termsOf module_

-- A name written as one lower-case word, as "hashmap" is for `HashMap`.
joined : String -> String
joined name = stemmed (Str.toLower name)

{- | The words of a text as they are compared: in lower case, a camel-case name
   taken apart, and without the endings of plurals and verb forms.

   > termsOf "makeDirAll creates matching directories"
   ["mak", "dir", "all", "creat", "match", "directory"] -}
termsOf : String -> List String
termsOf text = map (stemmed << Str.toLower) (runs (Str.chars text))

{- | The words of a query that are looked for: each once, and without passing
   words, unless it has no others.

   > askedWords "How do I sort a list?"
   ["sort", "list"]
   > askedWords "to"
   ["to"] -}
export
askedWords : String -> List String
askedWords text =
  let words = unique (termsOf text)
  let asking = elem "how" words
  let isPassing word =
    elem word passingWords || asking && elem word ["how", "do"]
  match filter (not << isPassing) words
    [] => words
    left => left

passingWords : List String
passingWords = ["a", "an", "the", "to", "into", "of", "my", "i", "and"]

-- The runs of one kind of character. A capital starts the run of small letters
-- after it.
runs : List Char -> List String
runs [] = []
runs (c :: rest)
  | isLowerAscii c = run isLowerAscii [c] rest
  | isUpperAscii c = match rest
    d :: _ if isLowerAscii d => run isLowerAscii [c] rest
    _ => run isUpperAscii [c] rest
  | isDigit c = run isDigit [c] rest
  | otherwise = runs rest

run : (Char -> Bool) -> List Char -> List Char -> List String
run belongs start rest =
  let (more, after) = span belongs rest
  Str.fromChars (start ++ more) :: runs after

-- "create", "creates", "created" and "creating" are one word. What is left need
-- not be a word itself.
stemmed : String -> String
stemmed word
  | Str.length word < 4 = word
  | Str.endsWith "ies" word = "\{cut 3 word}y"
  | otherwise = match orElse (verbStem "ing" word) (verbStem "ed" word)
    Some stem => stem
    None =>
      if Str.endsWith "s" word
        && not (any (end => Str.endsWith end word) ["ss", "us", "is"]) then
        withoutE (cut 1 word)
      else
        withoutE word

cut : Int -> String -> String
cut n word = Str.take (Str.length word - n) word

withoutE : String -> String
withoutE word =
  if Str.length word > 3 && Str.endsWith "e" word then cut 1 word else word

-- [word] without a verb ending, when a stem with a vowel is left. A doubled
-- last letter is single again, as in "mapping".
verbStem : String -> String -> Option String
verbStem ending word = match Str.stripSuffix ending word
  Some stem if Str.length stem >= 3 && Str.any isVowel stem =>
    let last = Str.drop (Str.length stem - 1) stem
    let doubled =
      Str.length stem > 3
        && Str.endsWith "\{last}\{last}" stem
        && not (elem last ["l", "s", "z"])
    Some (if doubled then cut 1 stem else stem)
  _ => None

isVowel : Char -> Bool
isVowel c = elem c ['a', 'e', 'i', 'o', 'u', 'y']

-- # Searching

{- | One page of what a query finds, best first. -}
export
search : Index -> Query -> Result SearchError Page
search index query =
  let text = Str.trim (Str.replaceAll "`" "" query.text)
  let mark = "\{index.digest}-\{intToString (queryMark query)}-"
  if text == "" then
    Err EmptyQuery
  else if query.limit < 1 || query.limit > largestPage then
    Err LimitOutOfRange
  else do
    start <- option (Ok 0) (startOf index.digest mark) query.after
    let all =
      filter (f => admits query index.entries[f.place]) (matches index text)
    let total = length all
    let stop = start + query.limit
    if start > 0 && start >= total then
      Err ForeignContinuation
    else
      Ok Page {
        hits =
          map
            (hitOf index)
            (take query.limit (drop start (best index stop all))),
        total = total,
        next = if stop < total then Some "\{mark}\{intToString stop}" else None,
      }

-- What tells one query from another in a continuation. The page size may
-- change from page to page.
queryMark : Query -> Int
queryMark query =
  bitAnd
    (hash (query.text, (map kindLabel query.kinds, query.module_)))
    intMaxBound

-- The position a continuation holds. [mark] is what this query's begin with,
-- and that begins with the catalog's digest.
startOf : String -> String -> String -> Result SearchError Int
startOf digest mark after = match andThen (Str.stripPrefix mark after) Int.parse
  Some n if n > 0 => Ok n
  _ if Str.startsWith "\{digest}-" after => Err ForeignContinuation
  _ => match Str.split "-" after
    [_, _, _] => Err StaleContinuation
    _ => Err ForeignContinuation

admits : Query -> DocEntry -> Bool
admits query e =
  (isEmpty query.kinds || elem e.kind query.kinds)
    && all (m => e.module_ == Some m) query.module_

-- What the words of a query add up to in one entry: `score` is more for a word
-- fewer entries have, and for a better place. `words` counts those the entry
-- has, `inName` those in the name, `inModule` those only its module's name has,
-- and `inHead` those anywhere but the text.
data Tally = Tally {
  score : Float,
  words : Int,
  inName : Int,
  inModule : Int,
  inHead : Int,
}

nothingFound : Tally
nothingFound =
  Tally { score = 0.0, words = 0, inName = 0, inModule = 0, inHead = 0 }

-- An entry that was found, by its position in the index. `converts` is for a
-- function that goes the way a query like `string to int` asks.
data Found = Found {
  place : Int,
  matched : Matched,
  tally : Tally,
  converts : Bool,
}

hitOf : Index -> Found -> Hit
hitOf index f = Hit {
  entry = index.entries[f.place],
  matched = f.matched,
  words = f.tally.words,
}

-- Everything that matches, in no order.
matches : Index -> String -> List Found
matches index text =
  let words = askedWords text
  let asked = conversionIn text
  let scored = match words
    -- An operator has no words, so it is looked for as it is written.
    [] => spelled index text
    _ => tallied index words
  let named =
    fold
      (acc (i, matched) => M.insertWith min i matched acc)
      M.empty
      (H.getOr [] text index.names)
  let unscored = fold (acc (i, _) => M.delete i acc) named scored
  let wanted = length words
  let found i tally matched =
    Found { place = i, matched = matched, tally = tally, converts = False }
  let judged (i, tally) =
    let usual = found i tally (M.getOr (placeOf wanted tally) i named)
    match andThen asked (wayOf index.entries[i])
      Some Asked =>
        { usual | matched = min InName usual.matched, converts = True }
      Some Opposite => { usual | matched = max InText usual.matched }
      None => usual
  let all =
    map judged scored
      ++ map ((i, matched) => found i nothingFound matched) (M.entries unscored)
  if any (f => f.matched <= InName) all then all else nearTo index text all

-- [all], with the entries whose names are a slip or two away from [text] moved
-- to a class of their own. Only a name is misspelled, so a query of several
-- words has none.
nearTo : Index -> String -> List Found -> List Found
nearTo index text all =
  let limit = if Str.length text < 8 then 1 else 2
  let slipsOf e =
    minimum (filterMap ((name, _) => slipsWithin limit text name) (namesOf e))
  let found (i, e) =
    map
      (slips => Found {
        place = i,
        matched = NearName,
        tally = { nothingFound | score = negate (intToFloat slips) },
        converts = False,
      })
      (slipsOf e)
  if Str.length text < 4 || Str.contains " " text then
    all
  else
    let near = filterMap found (toList (Array.indexed index.entries))
    let places = HS.fromList (map (f => f.place) near)
    near ++ filter (f => not (HS.has f.place places)) all

{- | How far apart two spellings are, in any case, or `None` past `limit`: the
   letters put in, left out or replaced, where two letters that changed places
   count once.

   > slipsWithin 1 "list.srotOn" "list.sortOn"
   Some 1
   > slipsWithin 1 "sort" "short"
   Some 1
   > slipsWithin 1 "sort" "shorts"
   None -}
export
slipsWithin : Int -> String -> String -> Option Int
slipsWithin limit asked name =
  let (a, b) = (Str.toLower asked, Str.toLower name)
  let isSwap () = sort (Str.chars a) == sort (Str.chars b)
  if abs (Str.length a - Str.length b) > limit then
    None
  else match editDistance a b
    2 if isSwap () => Some 1
    slips => if slips <= limit then Some slips else None

{- | How many letters have to be added, dropped or changed to make one text of
   the other. -}
export
editDistance : String -> String -> Int
editDistance a b =
  let letters = Str.chars b
  let nextRow above c = match above
    [] => []
    corner :: rest =>
      reverse (snd (fold (step c) ((corner, rest), [corner + 1]) letters))
  optionOr 0 (last (fold nextRow [0..=length letters] (Str.chars a)))
  where
    step c ((corner, above), row) d = match (above, row)
      (up :: rest, left :: _) =>
        let same = if c == d then corner else corner + 1
        ((up, rest), min same (1 + min up left) :: row)
      _ => ((corner, above), row)

-- # Conversions

-- The two words around `to`: what a conversion takes and what it gives.
conversionIn : String -> Option (String, String)
conversionIn text = do
  (from, to) <- orElse (Str.splitOnce " to " text) (Str.splitOnce " into " text)
  source <- last (askedWords from)
  target <- head (askedWords to)
  Some (source, target)

data Way = Asked | Opposite deriving (Eq, Debug)

-- Which way a function of one argument goes between two types. `string.length` is from a string
-- to an integer too, so what it gives has to be in its name or its module's.
wayOf : DocEntry -> (String, String) -> Option Way
wayOf e (source, target) = do
  guard (elem e.kind [StdlibValue, StdlibMethod])
  signature <- e.signature
  (_, type_) <- Str.splitOnce " : " signature
  (given, result) <- Str.splitOnce " -> " type_
  guard (not (Str.contains " -> " result))
  let takes = termsOf given
  let gives = termsOf result
  let called = termsOf e.name ++ option [] moduleTerms e.module_
  let goes a b = elem a takes && elem b gives && elem b called
  if goes source target then
    Some Asked
  else if goes target source then
    Some Opposite
  else
    None

-- At least the first [wanted] of what was found, best first. A common word is
-- in most entries, so a class is sorted only when a page reaches it.
best : Index -> Int -> List Found -> List Found
best index wanted all = go 0 wanted
  where
    go class left
      | left <= 0 || class > worstClass = []
      | otherwise =
        let these = filter (f => classOf f.matched == class) all
        sortOn (rankOf index) these ++ go (class + 1) (left - length these)

-- The classes of `Matched`, in its order.
classOf : Matched -> Int
classOf Exact = 0
classOf (ForeignName _) = 1
classOf NearName = 2
classOf InName = 3
classOf InSummary = 4
classOf InText = 5

worstClass : Int
worstClass = classOf InText

-- The entries that have some of [words].
tallied : Index -> List String -> List (Int, Tally)
tallied index words =
  let tallies = Array.make index.size nothingFound
  let count seen word =
    let having = H.getOr [] word index.places
    let rarity =
      log (intToFloat (index.size + 1) / intToFloat (length having + 1))
    fold
      (acc (i, field) =>
        let before = tallies[i]
        Array.setInPlace i (added before (worth index rarity i field)) tallies
        if before.words == 0 then i :: acc else acc)
      seen
      having
  map (i => (i, tallies[i])) (fold count [] words)

-- What one word of the query is worth in one entry.
worth : Index -> Float -> Int -> Field -> Tally
worth index rarity i field = Tally {
  score = rarity * weightOf field * layerWeight index.entries[i],
  words = 1,
  inName = if field == Name then 1 else 0,
  inModule = if field == Module then 1 else 0,
  inHead = if field == Body then 0 else 1,
}

added : Tally -> Tally -> Tally
added a b = Tally {
  score = a.score + b.score,
  words = a.words + b.words,
  inName = a.inName + b.inName,
  inModule = a.inModule + b.inModule,
  inHead = a.inHead + b.inHead,
}

-- A primitive the library wraps is worth less than its wrapper.
layerWeight : DocEntry -> Float
layerWeight e = if isPrimitive e then 0.75 else 1.0

isPrimitive : DocEntry -> Bool
isPrimitive e = elem e.module_ [Some "runtime", Some "fs_host", Some "env_host"]

-- The entries that have [text] in them just as it is.
spelled : Index -> String -> List (Int, Tally)
spelled index text =
  filterMap
    ((i, e) =>
      let head = Str.contains text e.name || Str.contains text e.summary
      if head || Str.contains text e.body then
        Some (i, { nothingFound | inHead = if head then 1 else 0 })
      else
        None)
    (toList (Array.indexed index.entries))

{- | What a query may call the entry, in its own names or another
   language's. -}
export
namesOf : DocEntry -> List (String, Matched)
namesOf e =
  map (name => (name, Exact)) (e.id :: e.name :: qualified e e.name)
    ++ flatMap
      (alias =>
        map (name => (name, ForeignName alias)) (alias :: qualified e alias))
      e.aliases

-- `hash_map.get` is also `HashMap.get`, as the program that imports the module
-- writes it, and `traverse` is also `Traversable.traverse`.
qualified : DocEntry -> String -> List String
qualified e name =
  map
    (q => "\{q}.\{name}")
    (somes [e.module_, map qualifierOf e.module_, e.parent])

{- | What an import of a module binds: `HashMap` for `hash_map`, and `Sha256`
   for `crypto.sha256`. -}
export
qualifierOf : String -> String
qualifierOf module_ =
  let segment = optionOr module_ (last (Str.split "." module_))
  Str.concat (map Str.capitalize (Str.split "_" segment))

-- Where the entry has the query's words, all [wanted] of them or some.
placeOf : Int -> Tally -> Matched
placeOf wanted tally
  | tally.inName > 0 && tally.inName + tally.inModule == wanted = InName
  | tally.inHead >= max 1 wanted = InSummary
  | otherwise = InText

-- The order among entries that have all the words. Something to call comes
-- before a type, an instance, a removed form or a primitive.
tierOf : Found -> DocEntry -> Int
tierOf f e
  | classOf f.matched < classOf InName || f.matched == InText = 0
  | isPrimitive e || elem e.kind [StdlibType, StdlibInstance, RemovedSyntax] = 2
  | f.converts = 0
  | otherwise = 1

-- What the entries of a class are sorted by. Entries with the very name asked
-- for are equally good, whatever else they say. A name made of few words
-- besides the query's is nearer to it, a word in the module's name counts half
-- of one in its own, and a prelude name needs no import. The
-- rest only makes the order total.
rankOf : Index ->
  Found ->
  ((Int, Float, Int), (DocKind, Option String, String, String))
rankOf index f =
  let e = index.entries[f.place]
  let score = match f.matched
    Exact | ForeignName _ => 0.0
    InName =>
      let asked = intToFloat f.tally.inName + intToFloat f.tally.inModule / 2.0
      let all = index.nameWords[f.place] + f.tally.inModule
      f.tally.score * asked / intToFloat all
    _ => f.tally.score
  let far = if e.module_ == Some "core" then 0 else 1
  ((tierOf f e, negate score, far), (e.kind, e.module_, e.name, e.id))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "eachWithIndex" false))))
(DUse false (UseAlias ("array") "Array"))
(DUse false (UseGroup ("char") ((mem "isDigit" false) (mem "isLowerAscii" false) (mem "isUpperAscii" false))))
(DUse false (UseGroup ("tools" "docs_catalog") ((mem "Catalog" true) (mem "DocEntry" true) (mem "DocKind" true) (mem "kindLabel" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "last" false) (mem "reverse" false) (mem "somes" false) (mem "sort" false) (mem "sortOn" false) (mem "span" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("string") "Str"))
(DData Public "Query" () ((variant "Query" (ConNamed (field "text" (TyCon "String")) (field "kinds" (TyApp (TyCon "List") (TyCon "DocKind"))) (field "module_" (TyApp (TyCon "Option") (TyCon "String"))) (field "limit" (TyCon "Int")) (field "after" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Query")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Query" ((rf "text" (PVar "$der$a0")) (rf "kinds" (PVar "$der$a1")) (rf "module_" (PVar "$der$a2")) (rf "limit" (PVar "$der$a3")) (rf "after" (PVar "$der$a4"))) false) (PRec "Query" ((rf "text" (PVar "$der$b0")) (rf "kinds" (PVar "$der$b1")) (rf "module_" (PVar "$der$b2")) (rf "limit" (PVar "$der$b3")) (rf "after" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "Query")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Query" ((rf "text" (PVar "$der$a0")) (rf "kinds" (PVar "$der$a1")) (rf "module_" (PVar "$der$a2")) (rf "limit" (PVar "$der$a3")) (rf "after" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Query {")) (ELit (LString " text = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", kinds = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", module_ = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", limit = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", after = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "Matched" () ((variant "Exact" (ConPos)) (variant "ForeignName" (ConPos (TyCon "String"))) (variant "NearName" (ConPos)) (variant "InName" (ConPos)) (variant "InSummary" (ConPos)) (variant "InText" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Matched")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Exact") (PCon "Exact")) () (EVar "True")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "ForeignName" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NearName") (PCon "NearName")) () (EVar "True")) (arm (PTuple (PCon "InName") (PCon "InName")) () (EVar "True")) (arm (PTuple (PCon "InSummary") (PCon "InSummary")) () (EVar "True")) (arm (PTuple (PCon "InText") (PCon "InText")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Matched")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Exact") (PCon "Exact")) () (EVar "Eq")) (arm (PTuple (PCon "Exact") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "Exact") (PCon "NearName")) () (EVar "Lt")) (arm (PTuple (PCon "Exact") (PCon "InName")) () (EVar "Lt")) (arm (PTuple (PCon "Exact") (PCon "InSummary")) () (EVar "Lt")) (arm (PTuple (PCon "Exact") (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "ForeignName" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "NearName")) () (EVar "Lt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "InName")) () (EVar "Lt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "InSummary")) () (EVar "Lt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "NearName") (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "NearName") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "NearName") (PCon "NearName")) () (EVar "Eq")) (arm (PTuple (PCon "NearName") (PCon "InName")) () (EVar "Lt")) (arm (PTuple (PCon "NearName") (PCon "InSummary")) () (EVar "Lt")) (arm (PTuple (PCon "NearName") (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "InName") (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "InName") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "InName") (PCon "NearName")) () (EVar "Gt")) (arm (PTuple (PCon "InName") (PCon "InName")) () (EVar "Eq")) (arm (PTuple (PCon "InName") (PCon "InSummary")) () (EVar "Lt")) (arm (PTuple (PCon "InName") (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "InSummary") (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "InSummary") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "InSummary") (PCon "NearName")) () (EVar "Gt")) (arm (PTuple (PCon "InSummary") (PCon "InName")) () (EVar "Gt")) (arm (PTuple (PCon "InSummary") (PCon "InSummary")) () (EVar "Eq")) (arm (PTuple (PCon "InSummary") (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "InText") (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "NearName")) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "InName")) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "InSummary")) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "InText")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Matched")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Exact") () (ELit (LString "Exact"))) (arm (PCon "ForeignName" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ForeignName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NearName") () (ELit (LString "NearName"))) (arm (PCon "InName") () (ELit (LString "InName"))) (arm (PCon "InSummary") () (ELit (LString "InSummary"))) (arm (PCon "InText") () (ELit (LString "InText")))))))
(DData Public "Hit" () ((variant "Hit" (ConNamed (field "entry" (TyCon "DocEntry")) (field "matched" (TyCon "Matched")) (field "words" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Hit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Hit" ((rf "entry" (PVar "$der$a0")) (rf "matched" (PVar "$der$a1")) (rf "words" (PVar "$der$a2"))) false) (PRec "Hit" ((rf "entry" (PVar "$der$b0")) (rf "matched" (PVar "$der$b1")) (rf "words" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Hit")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Hit" ((rf "entry" (PVar "$der$a0")) (rf "matched" (PVar "$der$a1")) (rf "words" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Hit {")) (ELit (LString " entry = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", matched = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", words = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "Page" () ((variant "Page" (ConNamed (field "hits" (TyApp (TyCon "List") (TyCon "Hit"))) (field "total" (TyCon "Int")) (field "next" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Page")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Page" ((rf "hits" (PVar "$der$a0")) (rf "total" (PVar "$der$a1")) (rf "next" (PVar "$der$a2"))) false) (PRec "Page" ((rf "hits" (PVar "$der$b0")) (rf "total" (PVar "$der$b1")) (rf "next" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Page")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Page" ((rf "hits" (PVar "$der$a0")) (rf "total" (PVar "$der$a1")) (rf "next" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Page {")) (ELit (LString " hits = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", total = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", next = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "SearchError" () ((variant "EmptyQuery" (ConPos)) (variant "LimitOutOfRange" (ConPos)) (variant "StaleContinuation" (ConPos)) (variant "ForeignContinuation" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SearchError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EmptyQuery") (PCon "EmptyQuery")) () (EVar "True")) (arm (PTuple (PCon "LimitOutOfRange") (PCon "LimitOutOfRange")) () (EVar "True")) (arm (PTuple (PCon "StaleContinuation") (PCon "StaleContinuation")) () (EVar "True")) (arm (PTuple (PCon "ForeignContinuation") (PCon "ForeignContinuation")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SearchError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmptyQuery") () (ELit (LString "EmptyQuery"))) (arm (PCon "LimitOutOfRange") () (ELit (LString "LimitOutOfRange"))) (arm (PCon "StaleContinuation") () (ELit (LString "StaleContinuation"))) (arm (PCon "ForeignContinuation") () (ELit (LString "ForeignContinuation")))))))
(DImpl true "Display" ((TyCon "SearchError")) () ((im "display" ((PCon "EmptyQuery")) (ELit (LString "the query is empty"))) (im "display" ((PCon "LimitOutOfRange")) (EBinOp "++" (EBinOp "++" (ELit (LString "`limit` must be from 1 to ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "largestPage")))) (ELit (LString "")))) (im "display" ((PCon "StaleContinuation")) (ELit (LString "stale-continuation: the documentation has changed since that page; search again without `after`"))) (im "display" ((PCon "ForeignContinuation")) (ELit (LString "`after` is not a continuation of this query; search again without it")))))
(DTypeSig true "largestPage" (TyCon "Int"))
(DFunDef false "largestPage" () (ELit (LInt 50)))
(DData Abstract "Index" () ((variant "Index" (ConNamed (field "digest" (TyCon "String")) (field "size" (TyCon "Int")) (field "entries" (TyApp (TyCon "Array") (TyCon "DocEntry"))) (field "nameWords" (TyApp (TyCon "Array") (TyCon "Int"))) (field "names" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Matched"))))) (field "places" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Field")))))))) ())
(DData Private "Field" () ((variant "Name" (ConPos)) (variant "Module" (ConPos)) (variant "Alias" (ConPos)) (variant "Summary" (ConPos)) (variant "Body" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Field")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Name") (PCon "Name")) () (EVar "True")) (arm (PTuple (PCon "Module") (PCon "Module")) () (EVar "True")) (arm (PTuple (PCon "Alias") (PCon "Alias")) () (EVar "True")) (arm (PTuple (PCon "Summary") (PCon "Summary")) () (EVar "True")) (arm (PTuple (PCon "Body") (PCon "Body")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Field")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Name") () (ELit (LString "Name"))) (arm (PCon "Module") () (ELit (LString "Module"))) (arm (PCon "Alias") () (ELit (LString "Alias"))) (arm (PCon "Summary") () (ELit (LString "Summary"))) (arm (PCon "Body") () (ELit (LString "Body")))))))
(DTypeSig false "weightOf" (TyFun (TyCon "Field") (TyCon "Float")))
(DFunDef false "weightOf" ((PCon "Module")) (ELit (LFloat 4.5)))
(DFunDef false "weightOf" ((PCon "Name")) (ELit (LFloat 4.0)))
(DFunDef false "weightOf" ((PCon "Alias")) (ELit (LFloat 3.0)))
(DFunDef false "weightOf" ((PCon "Summary")) (ELit (LFloat 2.0)))
(DFunDef false "weightOf" ((PCon "Body")) (ELit (LFloat 1.0)))
(DTypeSig true "newIndex" (TyFun (TyCon "Catalog") (TyCon "Index")))
(DFunDef false "newIndex" ((PVar "catalog")) (EBlock (DoLet false false (PVar "entries") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "catalog") "entries"))) (DoLet false false (PVar "names") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "places") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "eachWithIndex") (ELam ((PVar "i") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "name") (PVar "matched"))) (EApp (EApp (EApp (EApp (EVar "H.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "name")) (EListLit (ETuple (EVar "i") (EVar "matched")))) (EVar "names")))) (EApp (EVar "namesOf") (EVar "e")))) (DoExpr (EApp (EApp (EApp (EVar "record") (EVar "places")) (EVar "i")) (EVar "e")))))) (EVar "entries"))) (DoExpr (ERecordCreate "Index" ((fa "digest" (EFieldAccess (EVar "catalog") "digest")) (fa "size" (EApp (EVar "arrayLength") (EVar "entries"))) (fa "entries" (EVar "entries")) (fa "nameWords" (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "length") (EApp (EVar "askedWords") (EFieldAccess (EVar "e") "name"))))) (EVar "entries"))) (fa "names" (EVar "names")) (fa "places" (EVar "places")))))))
(DTypeSig false "record" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Field")))) (TyFun (TyCon "Int") (TyFun (TyCon "DocEntry") (TyCon "Unit")))))
(DFunDef false "record" ((PVar "places") (PVar "i") (PVar "e")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false true (PVar "note") (ELam ((PVar "field")) (ELam ((PVar "words")) (EApp (EApp (EVar "each") (ELam ((PVar "word")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "H.has") (EVar "word")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "word")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "H.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "word")) (EListLit (ETuple (EVar "i") (EVar "field")))) (EVar "places")))) (ELit LUnit)))) (EVar "words"))))) (DoExpr (EApp (EApp (EVar "note") (EVar "Name")) (EBinOp "::" (EApp (EVar "joined") (EFieldAccess (EVar "e") "name")) (EApp (EVar "termsOf") (EFieldAccess (EVar "e") "name"))))) (DoExpr (EApp (EApp (EVar "note") (EVar "Module")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "moduleTerms")) (EFieldAccess (EVar "e") "module_")))) (DoExpr (EApp (EApp (EVar "note") (EVar "Alias")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EBinOp "::" (EApp (EVar "joined") (EVar "name")) (EApp (EVar "termsOf") (EVar "name"))))) (EFieldAccess (EVar "e") "aliases")))) (DoExpr (EApp (EApp (EVar "note") (EVar "Summary")) (EApp (EVar "termsOf") (EFieldAccess (EVar "e") "summary")))) (DoExpr (EApp (EApp (EVar "note") (EVar "Body")) (EApp (EVar "termsOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "e") "signature")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "body"))) (ELit (LString ""))))))))
(DTypeSig false "moduleTerms" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleTerms" ((PVar "module_")) (EIf (EApp (EApp (EVar "elem") (EVar "module_")) (EListLit (ELit (LString "core")) (ELit (LString "runtime")))) (EListLit) (EBinOp "::" (EApp (EVar "joined") (EApp (EApp (EVar "optionOr") (EVar "module_")) (EApp (EVar "last") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "module_"))))) (EApp (EVar "termsOf") (EVar "module_")))))
(DTypeSig false "joined" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "joined" ((PVar "name")) (EApp (EVar "stemmed") (EApp (EVar "Str.toLower") (EVar "name"))))
(DTypeSig false "termsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "termsOf" ((PVar "text")) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "stemmed") (EVar "Str.toLower"))) (EApp (EVar "runs") (EApp (EVar "Str.chars") (EVar "text")))))
(DTypeSig true "askedWords" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "askedWords" ((PVar "text")) (EBlock (DoLet false false (PVar "words") (EApp (EVar "unique") (EApp (EVar "termsOf") (EVar "text")))) (DoLet false false (PVar "asking") (EApp (EApp (EVar "elem") (ELit (LString "how"))) (EVar "words"))) (DoLet false true (PVar "isPassing") (ELam ((PVar "word")) (EBinOp "||" (EApp (EApp (EVar "elem") (EVar "word")) (EVar "passingWords")) (EBinOp "&&" (EVar "asking") (EApp (EApp (EVar "elem") (EVar "word")) (EListLit (ELit (LString "how")) (ELit (LString "do")))))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isPassing"))) (EVar "words")) (arm (PList) () (EVar "words")) (arm (PVar "left") () (EVar "left"))))))
(DTypeSig false "passingWords" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "passingWords" () (EListLit (ELit (LString "a")) (ELit (LString "an")) (ELit (LString "the")) (ELit (LString "to")) (ELit (LString "into")) (ELit (LString "of")) (ELit (LString "my")) (ELit (LString "i")) (ELit (LString "and"))))
(DTypeSig false "runs" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runs" ((PList)) (EListLit))
(DFunDef false "runs" ((PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "isLowerAscii") (EVar "c")) (EApp (EApp (EApp (EVar "run") (EVar "isLowerAscii")) (EListLit (EVar "c"))) (EVar "rest")) (EIf (EApp (EVar "isUpperAscii") (EVar "c")) (EMatch (EVar "rest") (arm (PCons (PVar "d") PWild) ((GBool (EApp (EVar "isLowerAscii") (EVar "d")))) (EApp (EApp (EApp (EVar "run") (EVar "isLowerAscii")) (EListLit (EVar "c"))) (EVar "rest"))) (arm PWild () (EApp (EApp (EApp (EVar "run") (EVar "isUpperAscii")) (EListLit (EVar "c"))) (EVar "rest")))) (EIf (EApp (EVar "isDigit") (EVar "c")) (EApp (EApp (EApp (EVar "run") (EVar "isDigit")) (EListLit (EVar "c"))) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EVar "runs") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "run" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "run" ((PVar "belongs") (PVar "start") (PVar "rest")) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "after")) (EApp (EApp (EVar "span") (EVar "belongs")) (EVar "rest"))) (DoExpr (EBinOp "::" (EApp (EVar "Str.fromChars") (EBinOp "++" (EVar "start") (EVar "more"))) (EApp (EVar "runs") (EVar "after"))))))
(DTypeSig false "stemmed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stemmed" ((PVar "word")) (EIf (EBinOp "<" (EApp (EVar "Str.length") (EVar "word")) (ELit (LInt 4))) (EVar "word") (EIf (EApp (EApp (EVar "Str.endsWith") (ELit (LString "ies"))) (EVar "word")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "cut") (ELit (LInt 3))) (EVar "word")))) (ELit (LString "y"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "verbStem") (ELit (LString "ing"))) (EVar "word"))) (EApp (EApp (EVar "verbStem") (ELit (LString "ed"))) (EVar "word"))) (arm (PCon "Some" (PVar "stem")) () (EVar "stem")) (arm (PCon "None") () (EIf (EBinOp "&&" (EApp (EApp (EVar "Str.endsWith") (ELit (LString "s"))) (EVar "word")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "end")) (EApp (EApp (EVar "Str.endsWith") (EVar "end")) (EVar "word")))) (EListLit (ELit (LString "ss")) (ELit (LString "us")) (ELit (LString "is")))))) (EApp (EVar "withoutE") (EApp (EApp (EVar "cut") (ELit (LInt 1))) (EVar "word"))) (EApp (EVar "withoutE") (EVar "word"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "cut" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "cut" ((PVar "n") (PVar "word")) (EApp (EApp (EVar "Str.take") (EBinOp "-" (EApp (EVar "Str.length") (EVar "word")) (EVar "n"))) (EVar "word")))
(DTypeSig false "withoutE" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutE" ((PVar "word")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "Str.length") (EVar "word")) (ELit (LInt 3))) (EApp (EApp (EVar "Str.endsWith") (ELit (LString "e"))) (EVar "word"))) (EApp (EApp (EVar "cut") (ELit (LInt 1))) (EVar "word")) (EVar "word")))
(DTypeSig false "verbStem" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "verbStem" ((PVar "ending") (PVar "word")) (EMatch (EApp (EApp (EVar "Str.stripSuffix") (EVar "ending")) (EVar "word")) (arm (PCon "Some" (PVar "stem")) ((GBool (EBinOp "&&" (EBinOp ">=" (EApp (EVar "Str.length") (EVar "stem")) (ELit (LInt 3))) (EApp (EApp (EVar "Str.any") (EVar "isVowel")) (EVar "stem"))))) (EBlock (DoLet false false (PVar "last") (EApp (EApp (EVar "Str.drop") (EBinOp "-" (EApp (EVar "Str.length") (EVar "stem")) (ELit (LInt 1)))) (EVar "stem"))) (DoLet false false (PVar "doubled") (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "Str.length") (EVar "stem")) (ELit (LInt 3))) (EApp (EApp (EVar "Str.endsWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "last"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "last"))) (ELit (LString "")))) (EVar "stem"))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "last")) (EListLit (ELit (LString "l")) (ELit (LString "s")) (ELit (LString "z"))))))) (DoExpr (EApp (EVar "Some") (EIf (EVar "doubled") (EApp (EApp (EVar "cut") (ELit (LInt 1))) (EVar "stem")) (EVar "stem")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isVowel" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isVowel" ((PVar "c")) (EApp (EApp (EVar "elem") (EVar "c")) (EListLit (ELit (LChar "a")) (ELit (LChar "e")) (ELit (LChar "i")) (ELit (LChar "o")) (ELit (LChar "u")) (ELit (LChar "y")))))
(DTypeSig true "search" (TyFun (TyCon "Index") (TyFun (TyCon "Query") (TyApp (TyApp (TyCon "Result") (TyCon "SearchError")) (TyCon "Page")))))
(DFunDef false "search" ((PVar "index") (PVar "query")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "Str.trim") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EFieldAccess (EVar "query") "text")))) (DoLet false false (PVar "mark") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "index") "digest"))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "queryMark") (EVar "query"))))) (ELit (LString "-")))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (EVar "EmptyQuery")) (EIf (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "query") "limit") (ELit (LInt 1))) (EBinOp ">" (EFieldAccess (EVar "query") "limit") (EVar "largestPage"))) (EApp (EVar "Err") (EVar "LimitOutOfRange")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "option") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "startOf") (EFieldAccess (EVar "index") "digest")) (EVar "mark"))) (EFieldAccess (EVar "query") "after"))) (ELam ((PVar "start")) (ELet false (PVar "all") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EApp (EVar "admits") (EVar "query")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "index") "entries")) (EFieldAccess (EVar "f") "place"))))) (EApp (EApp (EVar "matches") (EVar "index")) (EVar "text"))) (ELet false (PVar "total") (EApp (EVar "length") (EVar "all")) (ELet false (PVar "stop") (EBinOp "+" (EVar "start") (EFieldAccess (EVar "query") "limit")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "start") (ELit (LInt 0))) (EBinOp ">=" (EVar "start") (EVar "total"))) (EApp (EVar "Err") (EVar "ForeignContinuation")) (EApp (EVar "Ok") (ERecordCreate "Page" ((fa "hits" (EApp (EApp (EVar "map") (EApp (EVar "hitOf") (EVar "index"))) (EApp (EApp (EVar "take") (EFieldAccess (EVar "query") "limit")) (EApp (EApp (EVar "drop") (EVar "start")) (EApp (EApp (EApp (EVar "best") (EVar "index")) (EVar "stop")) (EVar "all")))))) (fa "total" (EVar "total")) (fa "next" (EIf (EBinOp "<" (EVar "stop") (EVar "total")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mark"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "stop")))) (ELit (LString "")))) (EVar "None")))))))))))))))))
(DTypeSig false "queryMark" (TyFun (TyCon "Query") (TyCon "Int")))
(DFunDef false "queryMark" ((PVar "query")) (EApp (EApp (EVar "bitAnd") (EApp (EVar "hash") (ETuple (EFieldAccess (EVar "query") "text") (ETuple (EApp (EApp (EVar "map") (EVar "kindLabel")) (EFieldAccess (EVar "query") "kinds")) (EFieldAccess (EVar "query") "module_"))))) (EVar "intMaxBound")))
(DTypeSig false "startOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SearchError")) (TyCon "Int"))))))
(DFunDef false "startOf" ((PVar "digest") (PVar "mark") (PVar "after")) (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "Str.stripPrefix") (EVar "mark")) (EVar "after"))) (EVar "Int.parse")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Ok") (EVar "n"))) (arm PWild ((GBool (EApp (EApp (EVar "Str.startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "-")))) (EVar "after")))) (EApp (EVar "Err") (EVar "ForeignContinuation"))) (arm PWild () (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "-"))) (EVar "after")) (arm (PList PWild PWild PWild) () (EApp (EVar "Err") (EVar "StaleContinuation"))) (arm PWild () (EApp (EVar "Err") (EVar "ForeignContinuation")))))))
(DTypeSig false "admits" (TyFun (TyCon "Query") (TyFun (TyCon "DocEntry") (TyCon "Bool"))))
(DFunDef false "admits" ((PVar "query") (PVar "e")) (EBinOp "&&" (EBinOp "||" (EApp (EVar "isEmpty") (EFieldAccess (EVar "query") "kinds")) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "e") "kind")) (EFieldAccess (EVar "query") "kinds"))) (EApp (EApp (EVar "all") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "e") "module_") (EApp (EVar "Some") (EVar "m"))))) (EFieldAccess (EVar "query") "module_"))))
(DData Private "Tally" () ((variant "Tally" (ConNamed (field "score" (TyCon "Float")) (field "words" (TyCon "Int")) (field "inName" (TyCon "Int")) (field "inModule" (TyCon "Int")) (field "inHead" (TyCon "Int"))))) ())
(DTypeSig false "nothingFound" (TyCon "Tally"))
(DFunDef false "nothingFound" () (ERecordCreate "Tally" ((fa "score" (ELit (LFloat 0.0))) (fa "words" (ELit (LInt 0))) (fa "inName" (ELit (LInt 0))) (fa "inModule" (ELit (LInt 0))) (fa "inHead" (ELit (LInt 0))))))
(DData Private "Found" () ((variant "Found" (ConNamed (field "place" (TyCon "Int")) (field "matched" (TyCon "Matched")) (field "tally" (TyCon "Tally")) (field "converts" (TyCon "Bool"))))) ())
(DTypeSig false "hitOf" (TyFun (TyCon "Index") (TyFun (TyCon "Found") (TyCon "Hit"))))
(DFunDef false "hitOf" ((PVar "index") (PVar "f")) (ERecordCreate "Hit" ((fa "entry" (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "index") "entries")) (EFieldAccess (EVar "f") "place"))) (fa "matched" (EFieldAccess (EVar "f") "matched")) (fa "words" (EFieldAccess (EFieldAccess (EVar "f") "tally") "words")))))
(DTypeSig false "matches" (TyFun (TyCon "Index") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Found")))))
(DFunDef false "matches" ((PVar "index") (PVar "text")) (EBlock (DoLet false false (PVar "words") (EApp (EVar "askedWords") (EVar "text"))) (DoLet false false (PVar "asked") (EApp (EVar "conversionIn") (EVar "text"))) (DoLet false false (PVar "scored") (EMatch (EVar "words") (arm (PList) () (EApp (EApp (EVar "spelled") (EVar "index")) (EVar "text"))) (arm PWild () (EApp (EApp (EVar "tallied") (EVar "index")) (EVar "words"))))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "matched"))) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (EVar "min")) (EVar "i")) (EVar "matched")) (EVar "acc")))) (EVar "M.empty")) (EApp (EApp (EApp (EVar "H.getOr") (EListLit)) (EVar "text")) (EFieldAccess (EVar "index") "names")))) (DoLet false false (PVar "unscored") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") PWild)) (EApp (EApp (EVar "M.delete") (EVar "i")) (EVar "acc")))) (EVar "named")) (EVar "scored"))) (DoLet false false (PVar "wanted") (EApp (EVar "length") (EVar "words"))) (DoLet false true (PVar "found") (ELam ((PVar "i")) (ELam ((PVar "tally")) (ELam ((PVar "matched")) (ERecordCreate "Found" ((fa "place" (EVar "i")) (fa "matched" (EVar "matched")) (fa "tally" (EVar "tally")) (fa "converts" (EVar "False")))))))) (DoLet false true (PVar "judged") (ELam ((PTuple (PVar "i") (PVar "tally"))) (EBlock (DoLet false false (PVar "usual") (EApp (EApp (EApp (EVar "found") (EVar "i")) (EVar "tally")) (EApp (EApp (EApp (EVar "M.getOr") (EApp (EApp (EVar "placeOf") (EVar "wanted")) (EVar "tally"))) (EVar "i")) (EVar "named")))) (DoExpr (EMatch (EApp (EApp (EVar "andThen") (EVar "asked")) (EApp (EVar "wayOf") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "index") "entries")) (EVar "i")))) (arm (PCon "Some" (PCon "Asked")) () (ERecordUpdate (EVar "usual") ((fa "matched" (EApp (EApp (EVar "min") (EVar "InName")) (EFieldAccess (EVar "usual") "matched"))) (fa "converts" (EVar "True"))))) (arm (PCon "Some" (PCon "Opposite")) () (ERecordUpdate (EVar "usual") ((fa "matched" (EApp (EApp (EVar "max") (EVar "InText")) (EFieldAccess (EVar "usual") "matched")))))) (arm (PCon "None") () (EVar "usual"))))))) (DoLet false false (PVar "all") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "judged")) (EVar "scored")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "matched"))) (EApp (EApp (EApp (EVar "found") (EVar "i")) (EVar "nothingFound")) (EVar "matched")))) (EApp (EVar "M.entries") (EVar "unscored"))))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "f")) (EBinOp "<=" (EFieldAccess (EVar "f") "matched") (EVar "InName")))) (EVar "all")) (EVar "all") (EApp (EApp (EApp (EVar "nearTo") (EVar "index")) (EVar "text")) (EVar "all"))))))
(DTypeSig false "nearTo" (TyFun (TyCon "Index") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Found")) (TyApp (TyCon "List") (TyCon "Found"))))))
(DFunDef false "nearTo" ((PVar "index") (PVar "text") (PVar "all")) (EBlock (DoLet false false (PVar "limit") (EIf (EBinOp "<" (EApp (EVar "Str.length") (EVar "text")) (ELit (LInt 8))) (ELit (LInt 1)) (ELit (LInt 2)))) (DoLet false true (PVar "slipsOf") (ELam ((PVar "e")) (EApp (EVar "minimum") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EApp (EVar "slipsWithin") (EVar "limit")) (EVar "text")) (EVar "name")))) (EApp (EVar "namesOf") (EVar "e")))))) (DoLet false true (PVar "found") (ELam ((PTuple (PVar "i") (PVar "e"))) (EApp (EApp (EVar "map") (ELam ((PVar "slips")) (ERecordCreate "Found" ((fa "place" (EVar "i")) (fa "matched" (EVar "NearName")) (fa "tally" (ERecordUpdate (EVar "nothingFound") ((fa "score" (EApp (EVar "negate") (EApp (EVar "intToFloat") (EVar "slips"))))))) (fa "converts" (EVar "False")))))) (EApp (EVar "slipsOf") (EVar "e"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "Str.length") (EVar "text")) (ELit (LInt 4))) (EApp (EApp (EVar "Str.contains") (ELit (LString " "))) (EVar "text"))) (EVar "all") (EBlock (DoLet false false (PVar "near") (EApp (EApp (EVar "filterMap") (EVar "found")) (EApp (EVar "toList") (EApp (EVar "Array.indexed") (EFieldAccess (EVar "index") "entries"))))) (DoLet false false (PVar "places") (EApp (EVar "HS.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "place"))) (EVar "near")))) (DoExpr (EBinOp "++" (EVar "near") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "HS.has") (EFieldAccess (EVar "f") "place")) (EVar "places"))))) (EVar "all")))))))))
(DTypeSig true "slipsWithin" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "slipsWithin" ((PVar "limit") (PVar "asked") (PVar "name")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (ETuple (EApp (EVar "Str.toLower") (EVar "asked")) (EApp (EVar "Str.toLower") (EVar "name")))) (DoLet false true (PVar "isSwap") (ELam ((PLit LUnit)) (EBinOp "==" (EApp (EVar "sort") (EApp (EVar "Str.chars") (EVar "a"))) (EApp (EVar "sort") (EApp (EVar "Str.chars") (EVar "b")))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "abs") (EBinOp "-" (EApp (EVar "Str.length") (EVar "a")) (EApp (EVar "Str.length") (EVar "b")))) (EVar "limit")) (EVar "None") (EMatch (EApp (EApp (EVar "editDistance") (EVar "a")) (EVar "b")) (arm (PLit (LInt 2)) ((GBool (EApp (EVar "isSwap") (ELit LUnit)))) (EApp (EVar "Some") (ELit (LInt 1)))) (arm (PVar "slips") () (EIf (EBinOp "<=" (EVar "slips") (EVar "limit")) (EApp (EVar "Some") (EVar "slips")) (EVar "None"))))))))
(DTypeSig true "editDistance" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "editDistance" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "step" (clause ((PVar "c") (PTuple (PTuple (PVar "corner") (PVar "above")) (PVar "row")) (PVar "d")) (EMatch (ETuple (EVar "above") (EVar "row")) (arm (PTuple (PCons (PVar "up") (PVar "rest")) (PCons (PVar "left") PWild)) () (EBlock (DoLet false false (PVar "same") (EIf (EBinOp "==" (EVar "c") (EVar "d")) (EVar "corner") (EBinOp "+" (EVar "corner") (ELit (LInt 1))))) (DoExpr (ETuple (ETuple (EVar "up") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "min") (EVar "same")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "min") (EVar "up")) (EVar "left")))) (EVar "row")))))) (arm PWild () (ETuple (ETuple (EVar "corner") (EVar "above")) (EVar "row"))))))) (EBlock (DoLet false false (PVar "letters") (EApp (EVar "Str.chars") (EVar "b"))) (DoLet false true (PVar "nextRow") (ELam ((PVar "above")) (ELam ((PVar "c")) (EMatch (EVar "above") (arm (PList) () (EListLit)) (arm (PCons (PVar "corner") (PVar "rest")) () (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "step") (EVar "c"))) (ETuple (ETuple (EVar "corner") (EVar "rest")) (EListLit (EBinOp "+" (EVar "corner") (ELit (LInt 1)))))) (EVar "letters"))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "last") (EApp (EApp (EApp (EVar "fold") (EVar "nextRow")) (ERangeList (ELit (LInt 0)) (EApp (EVar "length") (EVar "letters")) true)) (EApp (EVar "Str.chars") (EVar "a")))))))))
(DTypeSig false "conversionIn" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "conversionIn" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "Str.splitOnce") (ELit (LString " to "))) (EVar "text"))) (EApp (EApp (EVar "Str.splitOnce") (ELit (LString " into "))) (EVar "text")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "from") (PVar "to")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EApp (EVar "askedWords") (EVar "from")))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EVar "askedWords") (EVar "to")))) (ELam ((PVar "target")) (EApp (EVar "Some") (ETuple (EVar "source") (EVar "target"))))))))))))
(DData Private "Way" () ((variant "Asked" (ConPos)) (variant "Opposite" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Way")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Asked") (PCon "Asked")) () (EVar "True")) (arm (PTuple (PCon "Opposite") (PCon "Opposite")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Way")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Asked") () (ELit (LString "Asked"))) (arm (PCon "Opposite") () (ELit (LString "Opposite")))))))
(DTypeSig false "wayOf" (TyFun (TyCon "DocEntry") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Way")))))
(DFunDef false "wayOf" ((PVar "e") (PTuple (PVar "source") (PVar "target"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "guard") (EApp (EApp (EVar "elem") (EFieldAccess (EVar "e") "kind")) (EListLit (EVar "StdlibValue") (EVar "StdlibMethod"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "e") "signature")) (ELam ((PVar "signature")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.splitOnce") (ELit (LString " : "))) (EVar "signature"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "type_")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.splitOnce") (ELit (LString " -> "))) (EVar "type_"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "given") (PVar "result")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "guard") (EApp (EVar "not") (EApp (EApp (EVar "Str.contains") (ELit (LString " -> "))) (EVar "result"))))) (ELam (PWild) (ELet false (PVar "takes") (EApp (EVar "termsOf") (EVar "given")) (ELet false (PVar "gives") (EApp (EVar "termsOf") (EVar "result")) (ELet false (PVar "called") (EBinOp "++" (EApp (EVar "termsOf") (EFieldAccess (EVar "e") "name")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "moduleTerms")) (EFieldAccess (EVar "e") "module_"))) (ELet false (PVar "goes") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "a")) (EVar "takes")) (EApp (EApp (EVar "elem") (EVar "b")) (EVar "gives"))) (EApp (EApp (EVar "elem") (EVar "b")) (EVar "called"))))) (EIf (EApp (EApp (EVar "goes") (EVar "source")) (EVar "target")) (EApp (EVar "Some") (EVar "Asked")) (EIf (EApp (EApp (EVar "goes") (EVar "target")) (EVar "source")) (EApp (EVar "Some") (EVar "Opposite")) (EVar "None"))))))))))))))))))))))
(DTypeSig false "best" (TyFun (TyCon "Index") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Found")) (TyApp (TyCon "List") (TyCon "Found"))))))
(DFunDef false "best" ((PVar "index") (PVar "wanted") (PVar "all")) (ELetGroup ((lgb "go" (clause ((PVar "class") (PVar "left")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">" (EVar "class") (EVar "worstClass"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "these") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "==" (EApp (EVar "classOf") (EFieldAccess (EVar "f") "matched")) (EVar "class")))) (EVar "all"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "sortOn") (EApp (EVar "rankOf") (EVar "index"))) (EVar "these")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "class") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (EApp (EVar "length") (EVar "these"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "wanted"))))
(DTypeSig false "classOf" (TyFun (TyCon "Matched") (TyCon "Int")))
(DFunDef false "classOf" ((PCon "Exact")) (ELit (LInt 0)))
(DFunDef false "classOf" ((PCon "ForeignName" PWild)) (ELit (LInt 1)))
(DFunDef false "classOf" ((PCon "NearName")) (ELit (LInt 2)))
(DFunDef false "classOf" ((PCon "InName")) (ELit (LInt 3)))
(DFunDef false "classOf" ((PCon "InSummary")) (ELit (LInt 4)))
(DFunDef false "classOf" ((PCon "InText")) (ELit (LInt 5)))
(DTypeSig false "worstClass" (TyCon "Int"))
(DFunDef false "worstClass" () (EApp (EVar "classOf") (EVar "InText")))
(DTypeSig false "tallied" (TyFun (TyCon "Index") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Tally"))))))
(DFunDef false "tallied" ((PVar "index") (PVar "words")) (EBlock (DoLet false false (PVar "tallies") (EApp (EApp (EVar "Array.make") (EFieldAccess (EVar "index") "size")) (EVar "nothingFound"))) (DoLet false true (PVar "count") (ELam ((PVar "seen")) (ELam ((PVar "word")) (EBlock (DoLet false false (PVar "having") (EApp (EApp (EApp (EVar "H.getOr") (EListLit)) (EVar "word")) (EFieldAccess (EVar "index") "places"))) (DoLet false false (PVar "rarity") (EApp (EVar "log") (EBinOp "/" (EApp (EVar "intToFloat") (EBinOp "+" (EFieldAccess (EVar "index") "size") (ELit (LInt 1)))) (EApp (EVar "intToFloat") (EBinOp "+" (EApp (EVar "length") (EVar "having")) (ELit (LInt 1))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "field"))) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "$core.index") (EVar "tallies")) (EVar "i"))) (DoExpr (EApp (EApp (EApp (EVar "Array.setInPlace") (EVar "i")) (EApp (EApp (EVar "added") (EVar "before")) (EApp (EApp (EApp (EApp (EVar "worth") (EVar "index")) (EVar "rarity")) (EVar "i")) (EVar "field")))) (EVar "tallies"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "before") "words") (ELit (LInt 0))) (EBinOp "::" (EVar "i") (EVar "acc")) (EVar "acc")))))) (EVar "seen")) (EVar "having"))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EApp (EApp (EVar "$core.index") (EVar "tallies")) (EVar "i"))))) (EApp (EApp (EApp (EVar "fold") (EVar "count")) (EListLit)) (EVar "words"))))))
(DTypeSig false "worth" (TyFun (TyCon "Index") (TyFun (TyCon "Float") (TyFun (TyCon "Int") (TyFun (TyCon "Field") (TyCon "Tally"))))))
(DFunDef false "worth" ((PVar "index") (PVar "rarity") (PVar "i") (PVar "field")) (ERecordCreate "Tally" ((fa "score" (EBinOp "*" (EBinOp "*" (EVar "rarity") (EApp (EVar "weightOf") (EVar "field"))) (EApp (EVar "layerWeight") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "index") "entries")) (EVar "i"))))) (fa "words" (ELit (LInt 1))) (fa "inName" (EIf (EBinOp "==" (EVar "field") (EVar "Name")) (ELit (LInt 1)) (ELit (LInt 0)))) (fa "inModule" (EIf (EBinOp "==" (EVar "field") (EVar "Module")) (ELit (LInt 1)) (ELit (LInt 0)))) (fa "inHead" (EIf (EBinOp "==" (EVar "field") (EVar "Body")) (ELit (LInt 0)) (ELit (LInt 1)))))))
(DTypeSig false "added" (TyFun (TyCon "Tally") (TyFun (TyCon "Tally") (TyCon "Tally"))))
(DFunDef false "added" ((PVar "a") (PVar "b")) (ERecordCreate "Tally" ((fa "score" (EBinOp "+" (EFieldAccess (EVar "a") "score") (EFieldAccess (EVar "b") "score"))) (fa "words" (EBinOp "+" (EFieldAccess (EVar "a") "words") (EFieldAccess (EVar "b") "words"))) (fa "inName" (EBinOp "+" (EFieldAccess (EVar "a") "inName") (EFieldAccess (EVar "b") "inName"))) (fa "inModule" (EBinOp "+" (EFieldAccess (EVar "a") "inModule") (EFieldAccess (EVar "b") "inModule"))) (fa "inHead" (EBinOp "+" (EFieldAccess (EVar "a") "inHead") (EFieldAccess (EVar "b") "inHead"))))))
(DTypeSig false "layerWeight" (TyFun (TyCon "DocEntry") (TyCon "Float")))
(DFunDef false "layerWeight" ((PVar "e")) (EIf (EApp (EVar "isPrimitive") (EVar "e")) (ELit (LFloat 0.75)) (ELit (LFloat 1.0))))
(DTypeSig false "isPrimitive" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isPrimitive" ((PVar "e")) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "e") "module_")) (EListLit (EApp (EVar "Some") (ELit (LString "runtime"))) (EApp (EVar "Some") (ELit (LString "fs_host"))) (EApp (EVar "Some") (ELit (LString "env_host"))))))
(DTypeSig false "spelled" (TyFun (TyCon "Index") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Tally"))))))
(DFunDef false "spelled" ((PVar "index") (PVar "text")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "i") (PVar "e"))) (EBlock (DoLet false false (PVar "head") (EBinOp "||" (EApp (EApp (EVar "Str.contains") (EVar "text")) (EFieldAccess (EVar "e") "name")) (EApp (EApp (EVar "Str.contains") (EVar "text")) (EFieldAccess (EVar "e") "summary")))) (DoExpr (EIf (EBinOp "||" (EVar "head") (EApp (EApp (EVar "Str.contains") (EVar "text")) (EFieldAccess (EVar "e") "body"))) (EApp (EVar "Some") (ETuple (EVar "i") (ERecordUpdate (EVar "nothingFound") ((fa "inHead" (EIf (EVar "head") (ELit (LInt 1)) (ELit (LInt 0)))))))) (EVar "None")))))) (EApp (EVar "toList") (EApp (EVar "Array.indexed") (EFieldAccess (EVar "index") "entries")))))
(DTypeSig true "namesOf" (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Matched")))))
(DFunDef false "namesOf" ((PVar "e")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EVar "Exact")))) (EBinOp "::" (EFieldAccess (EVar "e") "id") (EBinOp "::" (EFieldAccess (EVar "e") "name") (EApp (EApp (EVar "qualified") (EVar "e")) (EFieldAccess (EVar "e") "name"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "alias")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "ForeignName") (EVar "alias"))))) (EBinOp "::" (EVar "alias") (EApp (EApp (EVar "qualified") (EVar "e")) (EVar "alias")))))) (EFieldAccess (EVar "e") "aliases"))))
(DTypeSig false "qualified" (TyFun (TyCon "DocEntry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "qualified" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EApp (EVar "somes") (EListLit (EFieldAccess (EVar "e") "module_") (EApp (EApp (EVar "map") (EVar "qualifierOf")) (EFieldAccess (EVar "e") "module_")) (EFieldAccess (EVar "e") "parent")))))
(DTypeSig true "qualifierOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "qualifierOf" ((PVar "module_")) (EBlock (DoLet false false (PVar "segment") (EApp (EApp (EVar "optionOr") (EVar "module_")) (EApp (EVar "last") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "module_"))))) (DoExpr (EApp (EVar "Str.concat") (EApp (EApp (EVar "map") (EVar "Str.capitalize")) (EApp (EApp (EVar "Str.split") (ELit (LString "_"))) (EVar "segment")))))))
(DTypeSig false "placeOf" (TyFun (TyCon "Int") (TyFun (TyCon "Tally") (TyCon "Matched"))))
(DFunDef false "placeOf" ((PVar "wanted") (PVar "tally")) (EIf (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "tally") "inName") (ELit (LInt 0))) (EBinOp "==" (EBinOp "+" (EFieldAccess (EVar "tally") "inName") (EFieldAccess (EVar "tally") "inModule")) (EVar "wanted"))) (EVar "InName") (EIf (EBinOp ">=" (EFieldAccess (EVar "tally") "inHead") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "wanted"))) (EVar "InSummary") (EIf (EVar "otherwise") (EVar "InText") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tierOf" (TyFun (TyCon "Found") (TyFun (TyCon "DocEntry") (TyCon "Int"))))
(DFunDef false "tierOf" ((PVar "f") (PVar "e")) (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "classOf") (EFieldAccess (EVar "f") "matched")) (EApp (EVar "classOf") (EVar "InName"))) (EBinOp "==" (EFieldAccess (EVar "f") "matched") (EVar "InText"))) (ELit (LInt 0)) (EIf (EBinOp "||" (EApp (EVar "isPrimitive") (EVar "e")) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "e") "kind")) (EListLit (EVar "StdlibType") (EVar "StdlibInstance") (EVar "RemovedSyntax")))) (ELit (LInt 2)) (EIf (EFieldAccess (EVar "f") "converts") (ELit (LInt 0)) (EIf (EVar "otherwise") (ELit (LInt 1)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "rankOf" (TyFun (TyCon "Index") (TyFun (TyCon "Found") (TyTuple (TyTuple (TyCon "Int") (TyCon "Float") (TyCon "Int")) (TyTuple (TyCon "DocKind") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String") (TyCon "String"))))))
(DFunDef false "rankOf" ((PVar "index") (PVar "f")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "index") "entries")) (EFieldAccess (EVar "f") "place"))) (DoLet false false (PVar "score") (EMatch (EFieldAccess (EVar "f") "matched") (arm (POr (PCon "Exact") (PCon "ForeignName" PWild)) () (ELit (LFloat 0.0))) (arm (PCon "InName") () (EBlock (DoLet false false (PVar "asked") (EBinOp "+" (EApp (EVar "intToFloat") (EFieldAccess (EFieldAccess (EVar "f") "tally") "inName")) (EBinOp "/" (EApp (EVar "intToFloat") (EFieldAccess (EFieldAccess (EVar "f") "tally") "inModule")) (ELit (LFloat 2.0))))) (DoLet false false (PVar "all") (EBinOp "+" (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "index") "nameWords")) (EFieldAccess (EVar "f") "place")) (EFieldAccess (EFieldAccess (EVar "f") "tally") "inModule"))) (DoExpr (EBinOp "/" (EBinOp "*" (EFieldAccess (EFieldAccess (EVar "f") "tally") "score") (EVar "asked")) (EApp (EVar "intToFloat") (EVar "all")))))) (arm PWild () (EFieldAccess (EFieldAccess (EVar "f") "tally") "score")))) (DoLet false false (PVar "far") (EIf (EBinOp "==" (EFieldAccess (EVar "e") "module_") (EApp (EVar "Some") (ELit (LString "core")))) (ELit (LInt 0)) (ELit (LInt 1)))) (DoExpr (ETuple (ETuple (EApp (EApp (EVar "tierOf") (EVar "f")) (EVar "e")) (EApp (EVar "negate") (EVar "score")) (EVar "far")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "module_") (EFieldAccess (EVar "e") "name") (EFieldAccess (EVar "e") "id"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "eachWithIndex" false))))
(DUse false (UseAlias ("array") "Array"))
(DUse false (UseGroup ("char") ((mem "isDigit" false) (mem "isLowerAscii" false) (mem "isUpperAscii" false))))
(DUse false (UseGroup ("tools" "docs_catalog") ((mem "Catalog" true) (mem "DocEntry" true) (mem "DocKind" true) (mem "kindLabel" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "last" false) (mem "reverse" false) (mem "somes" false) (mem "sort" false) (mem "sortOn" false) (mem "span" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("string") "Str"))
(DData Public "Query" () ((variant "Query" (ConNamed (field "text" (TyCon "String")) (field "kinds" (TyApp (TyCon "List") (TyCon "DocKind"))) (field "module_" (TyApp (TyCon "Option") (TyCon "String"))) (field "limit" (TyCon "Int")) (field "after" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Query")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Query" ((rf "text" (PVar "$der$a0")) (rf "kinds" (PVar "$der$a1")) (rf "module_" (PVar "$der$a2")) (rf "limit" (PVar "$der$a3")) (rf "after" (PVar "$der$a4"))) false) (PRec "Query" ((rf "text" (PVar "$der$b0")) (rf "kinds" (PVar "$der$b1")) (rf "module_" (PVar "$der$b2")) (rf "limit" (PVar "$der$b3")) (rf "after" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "Query")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Query" ((rf "text" (PVar "$der$a0")) (rf "kinds" (PVar "$der$a1")) (rf "module_" (PVar "$der$a2")) (rf "limit" (PVar "$der$a3")) (rf "after" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Query {")) (ELit (LString " text = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", kinds = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", module_ = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", limit = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", after = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "Matched" () ((variant "Exact" (ConPos)) (variant "ForeignName" (ConPos (TyCon "String"))) (variant "NearName" (ConPos)) (variant "InName" (ConPos)) (variant "InSummary" (ConPos)) (variant "InText" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Matched")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Exact") (PCon "Exact")) () (EVar "True")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "ForeignName" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NearName") (PCon "NearName")) () (EVar "True")) (arm (PTuple (PCon "InName") (PCon "InName")) () (EVar "True")) (arm (PTuple (PCon "InSummary") (PCon "InSummary")) () (EVar "True")) (arm (PTuple (PCon "InText") (PCon "InText")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Matched")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Exact") (PCon "Exact")) () (EVar "Eq")) (arm (PTuple (PCon "Exact") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Lt")) (arm (PTuple (PCon "Exact") (PCon "NearName")) () (EVar "Lt")) (arm (PTuple (PCon "Exact") (PCon "InName")) () (EVar "Lt")) (arm (PTuple (PCon "Exact") (PCon "InSummary")) () (EVar "Lt")) (arm (PTuple (PCon "Exact") (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "ForeignName" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "NearName")) () (EVar "Lt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "InName")) () (EVar "Lt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "InSummary")) () (EVar "Lt")) (arm (PTuple (PCon "ForeignName" (PVar "$der$a0")) (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "NearName") (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "NearName") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "NearName") (PCon "NearName")) () (EVar "Eq")) (arm (PTuple (PCon "NearName") (PCon "InName")) () (EVar "Lt")) (arm (PTuple (PCon "NearName") (PCon "InSummary")) () (EVar "Lt")) (arm (PTuple (PCon "NearName") (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "InName") (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "InName") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "InName") (PCon "NearName")) () (EVar "Gt")) (arm (PTuple (PCon "InName") (PCon "InName")) () (EVar "Eq")) (arm (PTuple (PCon "InName") (PCon "InSummary")) () (EVar "Lt")) (arm (PTuple (PCon "InName") (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "InSummary") (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "InSummary") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "InSummary") (PCon "NearName")) () (EVar "Gt")) (arm (PTuple (PCon "InSummary") (PCon "InName")) () (EVar "Gt")) (arm (PTuple (PCon "InSummary") (PCon "InSummary")) () (EVar "Eq")) (arm (PTuple (PCon "InSummary") (PCon "InText")) () (EVar "Lt")) (arm (PTuple (PCon "InText") (PCon "Exact")) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "ForeignName" (PVar "$der$b0"))) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "NearName")) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "InName")) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "InSummary")) () (EVar "Gt")) (arm (PTuple (PCon "InText") (PCon "InText")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Matched")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Exact") () (ELit (LString "Exact"))) (arm (PCon "ForeignName" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ForeignName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NearName") () (ELit (LString "NearName"))) (arm (PCon "InName") () (ELit (LString "InName"))) (arm (PCon "InSummary") () (ELit (LString "InSummary"))) (arm (PCon "InText") () (ELit (LString "InText")))))))
(DData Public "Hit" () ((variant "Hit" (ConNamed (field "entry" (TyCon "DocEntry")) (field "matched" (TyCon "Matched")) (field "words" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Hit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Hit" ((rf "entry" (PVar "$der$a0")) (rf "matched" (PVar "$der$a1")) (rf "words" (PVar "$der$a2"))) false) (PRec "Hit" ((rf "entry" (PVar "$der$b0")) (rf "matched" (PVar "$der$b1")) (rf "words" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Hit")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Hit" ((rf "entry" (PVar "$der$a0")) (rf "matched" (PVar "$der$a1")) (rf "words" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Hit {")) (ELit (LString " entry = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", matched = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", words = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "Page" () ((variant "Page" (ConNamed (field "hits" (TyApp (TyCon "List") (TyCon "Hit"))) (field "total" (TyCon "Int")) (field "next" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Page")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Page" ((rf "hits" (PVar "$der$a0")) (rf "total" (PVar "$der$a1")) (rf "next" (PVar "$der$a2"))) false) (PRec "Page" ((rf "hits" (PVar "$der$b0")) (rf "total" (PVar "$der$b1")) (rf "next" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Page")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Page" ((rf "hits" (PVar "$der$a0")) (rf "total" (PVar "$der$a1")) (rf "next" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Page {")) (ELit (LString " hits = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", total = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", next = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "SearchError" () ((variant "EmptyQuery" (ConPos)) (variant "LimitOutOfRange" (ConPos)) (variant "StaleContinuation" (ConPos)) (variant "ForeignContinuation" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SearchError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EmptyQuery") (PCon "EmptyQuery")) () (EVar "True")) (arm (PTuple (PCon "LimitOutOfRange") (PCon "LimitOutOfRange")) () (EVar "True")) (arm (PTuple (PCon "StaleContinuation") (PCon "StaleContinuation")) () (EVar "True")) (arm (PTuple (PCon "ForeignContinuation") (PCon "ForeignContinuation")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SearchError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmptyQuery") () (ELit (LString "EmptyQuery"))) (arm (PCon "LimitOutOfRange") () (ELit (LString "LimitOutOfRange"))) (arm (PCon "StaleContinuation") () (ELit (LString "StaleContinuation"))) (arm (PCon "ForeignContinuation") () (ELit (LString "ForeignContinuation")))))))
(DImpl true "Display" ((TyCon "SearchError")) () ((im "display" ((PCon "EmptyQuery")) (ELit (LString "the query is empty"))) (im "display" ((PCon "LimitOutOfRange")) (EBinOp "++" (EBinOp "++" (ELit (LString "`limit` must be from 1 to ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "largestPage")))) (ELit (LString "")))) (im "display" ((PCon "StaleContinuation")) (ELit (LString "stale-continuation: the documentation has changed since that page; search again without `after`"))) (im "display" ((PCon "ForeignContinuation")) (ELit (LString "`after` is not a continuation of this query; search again without it")))))
(DTypeSig true "largestPage" (TyCon "Int"))
(DFunDef false "largestPage" () (ELit (LInt 50)))
(DData Abstract "Index" () ((variant "Index" (ConNamed (field "digest" (TyCon "String")) (field "size" (TyCon "Int")) (field "entries" (TyApp (TyCon "Array") (TyCon "DocEntry"))) (field "nameWords" (TyApp (TyCon "Array") (TyCon "Int"))) (field "names" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Matched"))))) (field "places" (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Field")))))))) ())
(DData Private "Field" () ((variant "Name" (ConPos)) (variant "Module" (ConPos)) (variant "Alias" (ConPos)) (variant "Summary" (ConPos)) (variant "Body" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Field")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Name") (PCon "Name")) () (EVar "True")) (arm (PTuple (PCon "Module") (PCon "Module")) () (EVar "True")) (arm (PTuple (PCon "Alias") (PCon "Alias")) () (EVar "True")) (arm (PTuple (PCon "Summary") (PCon "Summary")) () (EVar "True")) (arm (PTuple (PCon "Body") (PCon "Body")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Field")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Name") () (ELit (LString "Name"))) (arm (PCon "Module") () (ELit (LString "Module"))) (arm (PCon "Alias") () (ELit (LString "Alias"))) (arm (PCon "Summary") () (ELit (LString "Summary"))) (arm (PCon "Body") () (ELit (LString "Body")))))))
(DTypeSig false "weightOf" (TyFun (TyCon "Field") (TyCon "Float")))
(DFunDef false "weightOf" ((PCon "Module")) (ELit (LFloat 4.5)))
(DFunDef false "weightOf" ((PCon "Name")) (ELit (LFloat 4.0)))
(DFunDef false "weightOf" ((PCon "Alias")) (ELit (LFloat 3.0)))
(DFunDef false "weightOf" ((PCon "Summary")) (ELit (LFloat 2.0)))
(DFunDef false "weightOf" ((PCon "Body")) (ELit (LFloat 1.0)))
(DTypeSig true "newIndex" (TyFun (TyCon "Catalog") (TyCon "Index")))
(DFunDef false "newIndex" ((PVar "catalog")) (EBlock (DoLet false false (PVar "entries") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "catalog") "entries"))) (DoLet false false (PVar "names") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "places") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "eachWithIndex") (ELam ((PVar "i") (PVar "e")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "name") (PVar "matched"))) (EApp (EApp (EApp (EApp (EVar "H.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "name")) (EListLit (ETuple (EVar "i") (EVar "matched")))) (EVar "names")))) (EApp (EVar "namesOf") (EVar "e")))) (DoExpr (EApp (EApp (EApp (EVar "record") (EVar "places")) (EVar "i")) (EVar "e")))))) (EVar "entries"))) (DoExpr (ERecordCreate "Index" ((fa "digest" (EFieldAccess (EVar "catalog") "digest")) (fa "size" (EApp (EVar "arrayLength") (EVar "entries"))) (fa "entries" (EVar "entries")) (fa "nameWords" (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EMethodRef "length") (EApp (EVar "askedWords") (EFieldAccess (EVar "e") "name"))))) (EVar "entries"))) (fa "names" (EVar "names")) (fa "places" (EVar "places")))))))
(DTypeSig false "record" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Field")))) (TyFun (TyCon "Int") (TyFun (TyCon "DocEntry") (TyCon "Unit")))))
(DFunDef false "record" ((PVar "places") (PVar "i") (PVar "e")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false true (PVar "note") (ELam ((PVar "field")) (ELam ((PVar "words")) (EApp (EApp (EDictApp "each") (ELam ((PVar "word")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "H.has") (EVar "word")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "word")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "H.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "word")) (EListLit (ETuple (EVar "i") (EVar "field")))) (EVar "places")))) (ELit LUnit)))) (EVar "words"))))) (DoExpr (EApp (EApp (EVar "note") (EVar "Name")) (EBinOp "::" (EApp (EVar "joined") (EFieldAccess (EVar "e") "name")) (EApp (EVar "termsOf") (EFieldAccess (EVar "e") "name"))))) (DoExpr (EApp (EApp (EVar "note") (EVar "Module")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "moduleTerms")) (EFieldAccess (EVar "e") "module_")))) (DoExpr (EApp (EApp (EVar "note") (EVar "Alias")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EBinOp "::" (EApp (EVar "joined") (EVar "name")) (EApp (EVar "termsOf") (EVar "name"))))) (EFieldAccess (EVar "e") "aliases")))) (DoExpr (EApp (EApp (EVar "note") (EVar "Summary")) (EApp (EVar "termsOf") (EFieldAccess (EVar "e") "summary")))) (DoExpr (EApp (EApp (EVar "note") (EVar "Body")) (EApp (EVar "termsOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "e") "signature")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "body"))) (ELit (LString ""))))))))
(DTypeSig false "moduleTerms" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "moduleTerms" ((PVar "module_")) (EIf (EApp (EApp (EDictApp "elem") (EVar "module_")) (EListLit (ELit (LString "core")) (ELit (LString "runtime")))) (EListLit) (EBinOp "::" (EApp (EVar "joined") (EApp (EApp (EVar "optionOr") (EVar "module_")) (EApp (EVar "last") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "module_"))))) (EApp (EVar "termsOf") (EVar "module_")))))
(DTypeSig false "joined" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "joined" ((PVar "name")) (EApp (EVar "stemmed") (EApp (EVar "Str.toLower") (EVar "name"))))
(DTypeSig false "termsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "termsOf" ((PVar "text")) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "stemmed") (EVar "Str.toLower"))) (EApp (EVar "runs") (EApp (EVar "Str.chars") (EVar "text")))))
(DTypeSig true "askedWords" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "askedWords" ((PVar "text")) (EBlock (DoLet false false (PVar "words") (EApp (EVar "unique") (EApp (EVar "termsOf") (EVar "text")))) (DoLet false false (PVar "asking") (EApp (EApp (EDictApp "elem") (ELit (LString "how"))) (EVar "words"))) (DoLet false true (PVar "isPassing") (ELam ((PVar "word")) (EBinOp "||" (EApp (EApp (EDictApp "elem") (EVar "word")) (EVar "passingWords")) (EBinOp "&&" (EVar "asking") (EApp (EApp (EDictApp "elem") (EVar "word")) (EListLit (ELit (LString "how")) (ELit (LString "do")))))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isPassing"))) (EVar "words")) (arm (PList) () (EVar "words")) (arm (PVar "left") () (EVar "left"))))))
(DTypeSig false "passingWords" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "passingWords" () (EListLit (ELit (LString "a")) (ELit (LString "an")) (ELit (LString "the")) (ELit (LString "to")) (ELit (LString "into")) (ELit (LString "of")) (ELit (LString "my")) (ELit (LString "i")) (ELit (LString "and"))))
(DTypeSig false "runs" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "runs" ((PList)) (EListLit))
(DFunDef false "runs" ((PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "isLowerAscii") (EVar "c")) (EApp (EApp (EApp (EVar "run") (EVar "isLowerAscii")) (EListLit (EVar "c"))) (EVar "rest")) (EIf (EApp (EVar "isUpperAscii") (EVar "c")) (EMatch (EVar "rest") (arm (PCons (PVar "d") PWild) ((GBool (EApp (EVar "isLowerAscii") (EVar "d")))) (EApp (EApp (EApp (EVar "run") (EVar "isLowerAscii")) (EListLit (EVar "c"))) (EVar "rest"))) (arm PWild () (EApp (EApp (EApp (EVar "run") (EVar "isUpperAscii")) (EListLit (EVar "c"))) (EVar "rest")))) (EIf (EApp (EVar "isDigit") (EVar "c")) (EApp (EApp (EApp (EVar "run") (EVar "isDigit")) (EListLit (EVar "c"))) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EVar "runs") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "run" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "run" ((PVar "belongs") (PVar "start") (PVar "rest")) (EBlock (DoLet false false (PTuple (PVar "more") (PVar "after")) (EApp (EApp (EVar "span") (EVar "belongs")) (EVar "rest"))) (DoExpr (EBinOp "::" (EApp (EVar "Str.fromChars") (EBinOp "++" (EVar "start") (EVar "more"))) (EApp (EVar "runs") (EVar "after"))))))
(DTypeSig false "stemmed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stemmed" ((PVar "word")) (EIf (EBinOp "<" (EApp (EVar "Str.length") (EVar "word")) (ELit (LInt 4))) (EVar "word") (EIf (EApp (EApp (EVar "Str.endsWith") (ELit (LString "ies"))) (EVar "word")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "cut") (ELit (LInt 3))) (EVar "word")))) (ELit (LString "y"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "verbStem") (ELit (LString "ing"))) (EVar "word"))) (EApp (EApp (EVar "verbStem") (ELit (LString "ed"))) (EVar "word"))) (arm (PCon "Some" (PVar "stem")) () (EVar "stem")) (arm (PCon "None") () (EIf (EBinOp "&&" (EApp (EApp (EVar "Str.endsWith") (ELit (LString "s"))) (EVar "word")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "end")) (EApp (EApp (EVar "Str.endsWith") (EVar "end")) (EVar "word")))) (EListLit (ELit (LString "ss")) (ELit (LString "us")) (ELit (LString "is")))))) (EApp (EVar "withoutE") (EApp (EApp (EVar "cut") (ELit (LInt 1))) (EVar "word"))) (EApp (EVar "withoutE") (EVar "word"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "cut" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "cut" ((PVar "n") (PVar "word")) (EApp (EApp (EVar "Str.take") (EBinOp "-" (EApp (EVar "Str.length") (EVar "word")) (EVar "n"))) (EVar "word")))
(DTypeSig false "withoutE" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutE" ((PVar "word")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "Str.length") (EVar "word")) (ELit (LInt 3))) (EApp (EApp (EVar "Str.endsWith") (ELit (LString "e"))) (EVar "word"))) (EApp (EApp (EVar "cut") (ELit (LInt 1))) (EVar "word")) (EVar "word")))
(DTypeSig false "verbStem" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "verbStem" ((PVar "ending") (PVar "word")) (EMatch (EApp (EApp (EVar "Str.stripSuffix") (EVar "ending")) (EVar "word")) (arm (PCon "Some" (PVar "stem")) ((GBool (EBinOp "&&" (EBinOp ">=" (EApp (EVar "Str.length") (EVar "stem")) (ELit (LInt 3))) (EApp (EApp (EVar "Str.any") (EVar "isVowel")) (EVar "stem"))))) (EBlock (DoLet false false (PVar "last") (EApp (EApp (EVar "Str.drop") (EBinOp "-" (EApp (EVar "Str.length") (EVar "stem")) (ELit (LInt 1)))) (EVar "stem"))) (DoLet false false (PVar "doubled") (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "Str.length") (EVar "stem")) (ELit (LInt 3))) (EApp (EApp (EVar "Str.endsWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "last"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "last"))) (ELit (LString "")))) (EVar "stem"))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "last")) (EListLit (ELit (LString "l")) (ELit (LString "s")) (ELit (LString "z"))))))) (DoExpr (EApp (EVar "Some") (EIf (EVar "doubled") (EApp (EApp (EVar "cut") (ELit (LInt 1))) (EVar "stem")) (EVar "stem")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isVowel" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isVowel" ((PVar "c")) (EApp (EApp (EDictApp "elem") (EVar "c")) (EListLit (ELit (LChar "a")) (ELit (LChar "e")) (ELit (LChar "i")) (ELit (LChar "o")) (ELit (LChar "u")) (ELit (LChar "y")))))
(DTypeSig true "search" (TyFun (TyCon "Index") (TyFun (TyCon "Query") (TyApp (TyApp (TyCon "Result") (TyCon "SearchError")) (TyCon "Page")))))
(DFunDef false "search" ((PVar "index") (PVar "query")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "Str.trim") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EFieldAccess (EVar "query") "text")))) (DoLet false false (PVar "mark") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EMethodRef "index") "digest"))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "queryMark") (EVar "query"))))) (ELit (LString "-")))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (EVar "EmptyQuery")) (EIf (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "query") "limit") (ELit (LInt 1))) (EBinOp ">" (EFieldAccess (EVar "query") "limit") (EVar "largestPage"))) (EApp (EVar "Err") (EVar "LimitOutOfRange")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "option") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "startOf") (EFieldAccess (EMethodRef "index") "digest")) (EVar "mark"))) (EFieldAccess (EVar "query") "after"))) (ELam ((PVar "start")) (ELet false (PVar "all") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EApp (EVar "admits") (EVar "query")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EMethodRef "index") "entries")) (EFieldAccess (EVar "f") "place"))))) (EApp (EApp (EVar "matches") (EMethodRef "index")) (EVar "text"))) (ELet false (PVar "total") (EApp (EMethodRef "length") (EDictApp "all")) (ELet false (PVar "stop") (EBinOp "+" (EVar "start") (EFieldAccess (EVar "query") "limit")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "start") (ELit (LInt 0))) (EBinOp ">=" (EVar "start") (EVar "total"))) (EApp (EVar "Err") (EVar "ForeignContinuation")) (EApp (EVar "Ok") (ERecordCreate "Page" ((fa "hits" (EApp (EApp (EMethodRef "map") (EApp (EVar "hitOf") (EMethodRef "index"))) (EApp (EApp (EVar "take") (EFieldAccess (EVar "query") "limit")) (EApp (EApp (EVar "drop") (EVar "start")) (EApp (EApp (EApp (EVar "best") (EMethodRef "index")) (EVar "stop")) (EDictApp "all")))))) (fa "total" (EVar "total")) (fa "next" (EIf (EBinOp "<" (EVar "stop") (EVar "total")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mark"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "stop")))) (ELit (LString "")))) (EVar "None")))))))))))))))))
(DTypeSig false "queryMark" (TyFun (TyCon "Query") (TyCon "Int")))
(DFunDef false "queryMark" ((PVar "query")) (EApp (EApp (EVar "bitAnd") (EApp (EMethodRef "hash") (ETuple (EFieldAccess (EVar "query") "text") (ETuple (EApp (EApp (EMethodRef "map") (EVar "kindLabel")) (EFieldAccess (EVar "query") "kinds")) (EFieldAccess (EVar "query") "module_"))))) (EVar "intMaxBound")))
(DTypeSig false "startOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SearchError")) (TyCon "Int"))))))
(DFunDef false "startOf" ((PVar "digest") (PVar "mark") (PVar "after")) (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "Str.stripPrefix") (EVar "mark")) (EVar "after"))) (EVar "Int.parse")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Ok") (EVar "n"))) (arm PWild ((GBool (EApp (EApp (EVar "Str.startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "digest"))) (ELit (LString "-")))) (EVar "after")))) (EApp (EVar "Err") (EVar "ForeignContinuation"))) (arm PWild () (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "-"))) (EVar "after")) (arm (PList PWild PWild PWild) () (EApp (EVar "Err") (EVar "StaleContinuation"))) (arm PWild () (EApp (EVar "Err") (EVar "ForeignContinuation")))))))
(DTypeSig false "admits" (TyFun (TyCon "Query") (TyFun (TyCon "DocEntry") (TyCon "Bool"))))
(DFunDef false "admits" ((PVar "query") (PVar "e")) (EBinOp "&&" (EBinOp "||" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "query") "kinds")) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "e") "kind")) (EFieldAccess (EVar "query") "kinds"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "e") "module_") (EApp (EVar "Some") (EVar "m"))))) (EFieldAccess (EVar "query") "module_"))))
(DData Private "Tally" () ((variant "Tally" (ConNamed (field "score" (TyCon "Float")) (field "words" (TyCon "Int")) (field "inName" (TyCon "Int")) (field "inModule" (TyCon "Int")) (field "inHead" (TyCon "Int"))))) ())
(DTypeSig false "nothingFound" (TyCon "Tally"))
(DFunDef false "nothingFound" () (ERecordCreate "Tally" ((fa "score" (ELit (LFloat 0.0))) (fa "words" (ELit (LInt 0))) (fa "inName" (ELit (LInt 0))) (fa "inModule" (ELit (LInt 0))) (fa "inHead" (ELit (LInt 0))))))
(DData Private "Found" () ((variant "Found" (ConNamed (field "place" (TyCon "Int")) (field "matched" (TyCon "Matched")) (field "tally" (TyCon "Tally")) (field "converts" (TyCon "Bool"))))) ())
(DTypeSig false "hitOf" (TyFun (TyCon "Index") (TyFun (TyCon "Found") (TyCon "Hit"))))
(DFunDef false "hitOf" ((PVar "index") (PVar "f")) (ERecordCreate "Hit" ((fa "entry" (EApp (EApp (EVar "$core.index") (EFieldAccess (EMethodRef "index") "entries")) (EFieldAccess (EVar "f") "place"))) (fa "matched" (EFieldAccess (EVar "f") "matched")) (fa "words" (EFieldAccess (EFieldAccess (EVar "f") "tally") "words")))))
(DTypeSig false "matches" (TyFun (TyCon "Index") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Found")))))
(DFunDef false "matches" ((PVar "index") (PVar "text")) (EBlock (DoLet false false (PVar "words") (EApp (EVar "askedWords") (EVar "text"))) (DoLet false false (PVar "asked") (EApp (EVar "conversionIn") (EVar "text"))) (DoLet false false (PVar "scored") (EMatch (EVar "words") (arm (PList) () (EApp (EApp (EVar "spelled") (EMethodRef "index")) (EVar "text"))) (arm PWild () (EApp (EApp (EVar "tallied") (EMethodRef "index")) (EVar "words"))))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "matched"))) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (EMethodRef "min")) (EVar "i")) (EVar "matched")) (EVar "acc")))) (EVar "M.empty")) (EApp (EApp (EApp (EVar "H.getOr") (EListLit)) (EVar "text")) (EFieldAccess (EMethodRef "index") "names")))) (DoLet false false (PVar "unscored") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") PWild)) (EApp (EApp (EVar "M.delete") (EVar "i")) (EVar "acc")))) (EVar "named")) (EVar "scored"))) (DoLet false false (PVar "wanted") (EApp (EMethodRef "length") (EVar "words"))) (DoLet false true (PVar "found") (ELam ((PVar "i")) (ELam ((PVar "tally")) (ELam ((PVar "matched")) (ERecordCreate "Found" ((fa "place" (EVar "i")) (fa "matched" (EVar "matched")) (fa "tally" (EVar "tally")) (fa "converts" (EVar "False")))))))) (DoLet false true (PVar "judged") (ELam ((PTuple (PVar "i") (PVar "tally"))) (EBlock (DoLet false false (PVar "usual") (EApp (EApp (EApp (EVar "found") (EVar "i")) (EVar "tally")) (EApp (EApp (EApp (EVar "M.getOr") (EApp (EApp (EVar "placeOf") (EVar "wanted")) (EVar "tally"))) (EVar "i")) (EVar "named")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "andThen") (EVar "asked")) (EApp (EVar "wayOf") (EApp (EApp (EVar "$core.index") (EFieldAccess (EMethodRef "index") "entries")) (EVar "i")))) (arm (PCon "Some" (PCon "Asked")) () (ERecordUpdate (EVar "usual") ((fa "matched" (EApp (EApp (EMethodRef "min") (EVar "InName")) (EFieldAccess (EVar "usual") "matched"))) (fa "converts" (EVar "True"))))) (arm (PCon "Some" (PCon "Opposite")) () (ERecordUpdate (EVar "usual") ((fa "matched" (EApp (EApp (EMethodRef "max") (EVar "InText")) (EFieldAccess (EVar "usual") "matched")))))) (arm (PCon "None") () (EVar "usual"))))))) (DoLet false false (PVar "all") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "judged")) (EVar "scored")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "matched"))) (EApp (EApp (EApp (EVar "found") (EVar "i")) (EVar "nothingFound")) (EVar "matched")))) (EApp (EVar "M.entries") (EVar "unscored"))))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "f")) (EBinOp "<=" (EFieldAccess (EVar "f") "matched") (EVar "InName")))) (EDictApp "all")) (EDictApp "all") (EApp (EApp (EApp (EVar "nearTo") (EMethodRef "index")) (EVar "text")) (EDictApp "all"))))))
(DTypeSig false "nearTo" (TyFun (TyCon "Index") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Found")) (TyApp (TyCon "List") (TyCon "Found"))))))
(DFunDef false "nearTo" ((PVar "index") (PVar "text") (PVar "all")) (EBlock (DoLet false false (PVar "limit") (EIf (EBinOp "<" (EApp (EVar "Str.length") (EVar "text")) (ELit (LInt 8))) (ELit (LInt 1)) (ELit (LInt 2)))) (DoLet false true (PVar "slipsOf") (ELam ((PVar "e")) (EApp (EDictApp "minimum") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EApp (EVar "slipsWithin") (EVar "limit")) (EVar "text")) (EVar "name")))) (EApp (EVar "namesOf") (EVar "e")))))) (DoLet false true (PVar "found") (ELam ((PTuple (PVar "i") (PVar "e"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slips")) (ERecordCreate "Found" ((fa "place" (EVar "i")) (fa "matched" (EVar "NearName")) (fa "tally" (ERecordUpdate (EVar "nothingFound") ((fa "score" (EApp (EMethodRef "negate") (EApp (EVar "intToFloat") (EVar "slips"))))))) (fa "converts" (EVar "False")))))) (EApp (EVar "slipsOf") (EVar "e"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "Str.length") (EVar "text")) (ELit (LInt 4))) (EApp (EApp (EVar "Str.contains") (ELit (LString " "))) (EVar "text"))) (EDictApp "all") (EBlock (DoLet false false (PVar "near") (EApp (EApp (EMethodRef "filterMap") (EVar "found")) (EApp (EMethodRef "toList") (EApp (EVar "Array.indexed") (EFieldAccess (EMethodRef "index") "entries"))))) (DoLet false false (PVar "places") (EApp (EVar "HS.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "place"))) (EVar "near")))) (DoExpr (EBinOp "++" (EVar "near") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "HS.has") (EFieldAccess (EVar "f") "place")) (EVar "places"))))) (EDictApp "all")))))))))
(DTypeSig true "slipsWithin" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "slipsWithin" ((PVar "limit") (PVar "asked") (PVar "name")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (ETuple (EApp (EVar "Str.toLower") (EVar "asked")) (EApp (EVar "Str.toLower") (EVar "name")))) (DoLet false true (PVar "isSwap") (ELam ((PLit LUnit)) (EBinOp "==" (EApp (EVar "sort") (EApp (EVar "Str.chars") (EVar "a"))) (EApp (EVar "sort") (EApp (EVar "Str.chars") (EVar "b")))))) (DoExpr (EIf (EBinOp ">" (EApp (EMethodRef "abs") (EBinOp "-" (EApp (EVar "Str.length") (EVar "a")) (EApp (EVar "Str.length") (EVar "b")))) (EVar "limit")) (EVar "None") (EMatch (EApp (EApp (EVar "editDistance") (EVar "a")) (EVar "b")) (arm (PLit (LInt 2)) ((GBool (EApp (EVar "isSwap") (ELit LUnit)))) (EApp (EVar "Some") (ELit (LInt 1)))) (arm (PVar "slips") () (EIf (EBinOp "<=" (EVar "slips") (EVar "limit")) (EApp (EVar "Some") (EVar "slips")) (EVar "None"))))))))
(DTypeSig true "editDistance" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "editDistance" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "step" (clause ((PVar "c") (PTuple (PTuple (PVar "corner") (PVar "above")) (PVar "row")) (PVar "d")) (EMatch (ETuple (EVar "above") (EVar "row")) (arm (PTuple (PCons (PVar "up") (PVar "rest")) (PCons (PVar "left") PWild)) () (EBlock (DoLet false false (PVar "same") (EIf (EBinOp "==" (EVar "c") (EVar "d")) (EVar "corner") (EBinOp "+" (EVar "corner") (ELit (LInt 1))))) (DoExpr (ETuple (ETuple (EVar "up") (EVar "rest")) (EBinOp "::" (EApp (EApp (EMethodRef "min") (EVar "same")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EMethodRef "min") (EVar "up")) (EVar "left")))) (EVar "row")))))) (arm PWild () (ETuple (ETuple (EVar "corner") (EVar "above")) (EVar "row"))))))) (EBlock (DoLet false false (PVar "letters") (EApp (EVar "Str.chars") (EVar "b"))) (DoLet false true (PVar "nextRow") (ELam ((PVar "above")) (ELam ((PVar "c")) (EMatch (EVar "above") (arm (PList) () (EListLit)) (arm (PCons (PVar "corner") (PVar "rest")) () (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "step") (EVar "c"))) (ETuple (ETuple (EVar "corner") (EVar "rest")) (EListLit (EBinOp "+" (EVar "corner") (ELit (LInt 1)))))) (EVar "letters"))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "last") (EApp (EApp (EApp (EMethodRef "fold") (EVar "nextRow")) (ERangeList (ELit (LInt 0)) (EApp (EMethodRef "length") (EVar "letters")) true)) (EApp (EVar "Str.chars") (EVar "a")))))))))
(DTypeSig false "conversionIn" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "conversionIn" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "Str.splitOnce") (ELit (LString " to "))) (EVar "text"))) (EApp (EApp (EVar "Str.splitOnce") (ELit (LString " into "))) (EVar "text")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "from") (PVar "to")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EApp (EVar "askedWords") (EVar "from")))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EVar "askedWords") (EVar "to")))) (ELam ((PVar "target")) (EApp (EVar "Some") (ETuple (EVar "source") (EVar "target"))))))))))))
(DData Private "Way" () ((variant "Asked" (ConPos)) (variant "Opposite" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Way")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Asked") (PCon "Asked")) () (EVar "True")) (arm (PTuple (PCon "Opposite") (PCon "Opposite")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Way")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Asked") () (ELit (LString "Asked"))) (arm (PCon "Opposite") () (ELit (LString "Opposite")))))))
(DTypeSig false "wayOf" (TyFun (TyCon "DocEntry") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Way")))))
(DFunDef false "wayOf" ((PVar "e") (PTuple (PVar "source") (PVar "target"))) (EApp (EApp (EVar "$core.andThen") (EApp (EDictApp "guard") (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "e") "kind")) (EListLit (EVar "StdlibValue") (EVar "StdlibMethod"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "e") "signature")) (ELam ((PVar "signature")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.splitOnce") (ELit (LString " : "))) (EVar "signature"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "type_")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.splitOnce") (ELit (LString " -> "))) (EVar "type_"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "given") (PVar "result")) () (EApp (EApp (EVar "$core.andThen") (EApp (EDictApp "guard") (EApp (EVar "not") (EApp (EApp (EVar "Str.contains") (ELit (LString " -> "))) (EVar "result"))))) (ELam (PWild) (ELet false (PVar "takes") (EApp (EVar "termsOf") (EVar "given")) (ELet false (PVar "gives") (EApp (EVar "termsOf") (EVar "result")) (ELet false (PVar "called") (EBinOp "++" (EApp (EVar "termsOf") (EFieldAccess (EVar "e") "name")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "moduleTerms")) (EFieldAccess (EVar "e") "module_"))) (ELet false (PVar "goes") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "a")) (EVar "takes")) (EApp (EApp (EDictApp "elem") (EVar "b")) (EVar "gives"))) (EApp (EApp (EDictApp "elem") (EVar "b")) (EVar "called"))))) (EIf (EApp (EApp (EVar "goes") (EVar "source")) (EVar "target")) (EApp (EVar "Some") (EVar "Asked")) (EIf (EApp (EApp (EVar "goes") (EVar "target")) (EVar "source")) (EApp (EVar "Some") (EVar "Opposite")) (EVar "None"))))))))))))))))))))))
(DTypeSig false "best" (TyFun (TyCon "Index") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Found")) (TyApp (TyCon "List") (TyCon "Found"))))))
(DFunDef false "best" ((PVar "index") (PVar "wanted") (PVar "all")) (ELetGroup ((lgb "go" (clause ((PVar "class") (PVar "left")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp ">" (EVar "class") (EVar "worstClass"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "these") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "==" (EApp (EVar "classOf") (EFieldAccess (EVar "f") "matched")) (EVar "class")))) (EDictApp "all"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "sortOn") (EApp (EVar "rankOf") (EMethodRef "index"))) (EVar "these")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "class") (ELit (LInt 1)))) (EBinOp "-" (EVar "left") (EApp (EMethodRef "length") (EVar "these"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "wanted"))))
(DTypeSig false "classOf" (TyFun (TyCon "Matched") (TyCon "Int")))
(DFunDef false "classOf" ((PCon "Exact")) (ELit (LInt 0)))
(DFunDef false "classOf" ((PCon "ForeignName" PWild)) (ELit (LInt 1)))
(DFunDef false "classOf" ((PCon "NearName")) (ELit (LInt 2)))
(DFunDef false "classOf" ((PCon "InName")) (ELit (LInt 3)))
(DFunDef false "classOf" ((PCon "InSummary")) (ELit (LInt 4)))
(DFunDef false "classOf" ((PCon "InText")) (ELit (LInt 5)))
(DTypeSig false "worstClass" (TyCon "Int"))
(DFunDef false "worstClass" () (EApp (EVar "classOf") (EVar "InText")))
(DTypeSig false "tallied" (TyFun (TyCon "Index") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Tally"))))))
(DFunDef false "tallied" ((PVar "index") (PVar "words")) (EBlock (DoLet false false (PVar "tallies") (EApp (EApp (EVar "Array.make") (EFieldAccess (EMethodRef "index") "size")) (EVar "nothingFound"))) (DoLet false true (PVar "count") (ELam ((PVar "seen")) (ELam ((PVar "word")) (EBlock (DoLet false false (PVar "having") (EApp (EApp (EApp (EVar "H.getOr") (EListLit)) (EVar "word")) (EFieldAccess (EMethodRef "index") "places"))) (DoLet false false (PVar "rarity") (EApp (EVar "log") (EBinOp "/" (EApp (EVar "intToFloat") (EBinOp "+" (EFieldAccess (EMethodRef "index") "size") (ELit (LInt 1)))) (EApp (EVar "intToFloat") (EBinOp "+" (EApp (EMethodRef "length") (EVar "having")) (ELit (LInt 1))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "field"))) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "$core.index") (EVar "tallies")) (EVar "i"))) (DoExpr (EApp (EApp (EApp (EVar "Array.setInPlace") (EVar "i")) (EApp (EApp (EVar "added") (EVar "before")) (EApp (EApp (EApp (EApp (EVar "worth") (EMethodRef "index")) (EVar "rarity")) (EVar "i")) (EVar "field")))) (EVar "tallies"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "before") "words") (ELit (LInt 0))) (EBinOp "::" (EVar "i") (EVar "acc")) (EVar "acc")))))) (EVar "seen")) (EVar "having"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EApp (EApp (EVar "$core.index") (EVar "tallies")) (EVar "i"))))) (EApp (EApp (EApp (EMethodRef "fold") (EDictApp "count")) (EListLit)) (EVar "words"))))))
(DTypeSig false "worth" (TyFun (TyCon "Index") (TyFun (TyCon "Float") (TyFun (TyCon "Int") (TyFun (TyCon "Field") (TyCon "Tally"))))))
(DFunDef false "worth" ((PVar "index") (PVar "rarity") (PVar "i") (PVar "field")) (ERecordCreate "Tally" ((fa "score" (EBinOp "*" (EBinOp "*" (EVar "rarity") (EApp (EVar "weightOf") (EVar "field"))) (EApp (EVar "layerWeight") (EApp (EApp (EVar "$core.index") (EFieldAccess (EMethodRef "index") "entries")) (EVar "i"))))) (fa "words" (ELit (LInt 1))) (fa "inName" (EIf (EBinOp "==" (EVar "field") (EVar "Name")) (ELit (LInt 1)) (ELit (LInt 0)))) (fa "inModule" (EIf (EBinOp "==" (EVar "field") (EVar "Module")) (ELit (LInt 1)) (ELit (LInt 0)))) (fa "inHead" (EIf (EBinOp "==" (EVar "field") (EVar "Body")) (ELit (LInt 0)) (ELit (LInt 1)))))))
(DTypeSig false "added" (TyFun (TyCon "Tally") (TyFun (TyCon "Tally") (TyCon "Tally"))))
(DFunDef false "added" ((PVar "a") (PVar "b")) (ERecordCreate "Tally" ((fa "score" (EBinOp "+" (EFieldAccess (EVar "a") "score") (EFieldAccess (EVar "b") "score"))) (fa "words" (EBinOp "+" (EFieldAccess (EVar "a") "words") (EFieldAccess (EVar "b") "words"))) (fa "inName" (EBinOp "+" (EFieldAccess (EVar "a") "inName") (EFieldAccess (EVar "b") "inName"))) (fa "inModule" (EBinOp "+" (EFieldAccess (EVar "a") "inModule") (EFieldAccess (EVar "b") "inModule"))) (fa "inHead" (EBinOp "+" (EFieldAccess (EVar "a") "inHead") (EFieldAccess (EVar "b") "inHead"))))))
(DTypeSig false "layerWeight" (TyFun (TyCon "DocEntry") (TyCon "Float")))
(DFunDef false "layerWeight" ((PVar "e")) (EIf (EApp (EVar "isPrimitive") (EVar "e")) (ELit (LFloat 0.75)) (ELit (LFloat 1.0))))
(DTypeSig false "isPrimitive" (TyFun (TyCon "DocEntry") (TyCon "Bool")))
(DFunDef false "isPrimitive" ((PVar "e")) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "e") "module_")) (EListLit (EApp (EVar "Some") (ELit (LString "runtime"))) (EApp (EVar "Some") (ELit (LString "fs_host"))) (EApp (EVar "Some") (ELit (LString "env_host"))))))
(DTypeSig false "spelled" (TyFun (TyCon "Index") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Tally"))))))
(DFunDef false "spelled" ((PVar "index") (PVar "text")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "i") (PVar "e"))) (EBlock (DoLet false false (PVar "head") (EBinOp "||" (EApp (EApp (EVar "Str.contains") (EVar "text")) (EFieldAccess (EVar "e") "name")) (EApp (EApp (EVar "Str.contains") (EVar "text")) (EFieldAccess (EVar "e") "summary")))) (DoExpr (EIf (EBinOp "||" (EVar "head") (EApp (EApp (EVar "Str.contains") (EVar "text")) (EFieldAccess (EVar "e") "body"))) (EApp (EVar "Some") (ETuple (EVar "i") (ERecordUpdate (EVar "nothingFound") ((fa "inHead" (EIf (EVar "head") (ELit (LInt 1)) (ELit (LInt 0)))))))) (EVar "None")))))) (EApp (EMethodRef "toList") (EApp (EVar "Array.indexed") (EFieldAccess (EMethodRef "index") "entries")))))
(DTypeSig true "namesOf" (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Matched")))))
(DFunDef false "namesOf" ((PVar "e")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EVar "Exact")))) (EBinOp "::" (EFieldAccess (EVar "e") "id") (EBinOp "::" (EFieldAccess (EVar "e") "name") (EApp (EApp (EVar "qualified") (EVar "e")) (EFieldAccess (EVar "e") "name"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "alias")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "ForeignName") (EVar "alias"))))) (EBinOp "::" (EVar "alias") (EApp (EApp (EVar "qualified") (EVar "e")) (EVar "alias")))))) (EFieldAccess (EVar "e") "aliases"))))
(DTypeSig false "qualified" (TyFun (TyCon "DocEntry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "qualified" ((PVar "e") (PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EApp (EVar "somes") (EListLit (EFieldAccess (EVar "e") "module_") (EApp (EApp (EMethodRef "map") (EVar "qualifierOf")) (EFieldAccess (EVar "e") "module_")) (EFieldAccess (EVar "e") "parent")))))
(DTypeSig true "qualifierOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "qualifierOf" ((PVar "module_")) (EBlock (DoLet false false (PVar "segment") (EApp (EApp (EVar "optionOr") (EVar "module_")) (EApp (EVar "last") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "module_"))))) (DoExpr (EApp (EVar "Str.concat") (EApp (EApp (EMethodRef "map") (EVar "Str.capitalize")) (EApp (EApp (EVar "Str.split") (ELit (LString "_"))) (EVar "segment")))))))
(DTypeSig false "placeOf" (TyFun (TyCon "Int") (TyFun (TyCon "Tally") (TyCon "Matched"))))
(DFunDef false "placeOf" ((PVar "wanted") (PVar "tally")) (EIf (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "tally") "inName") (ELit (LInt 0))) (EBinOp "==" (EBinOp "+" (EFieldAccess (EVar "tally") "inName") (EFieldAccess (EVar "tally") "inModule")) (EVar "wanted"))) (EVar "InName") (EIf (EBinOp ">=" (EFieldAccess (EVar "tally") "inHead") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "wanted"))) (EVar "InSummary") (EIf (EVar "otherwise") (EVar "InText") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tierOf" (TyFun (TyCon "Found") (TyFun (TyCon "DocEntry") (TyCon "Int"))))
(DFunDef false "tierOf" ((PVar "f") (PVar "e")) (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "classOf") (EFieldAccess (EVar "f") "matched")) (EApp (EVar "classOf") (EVar "InName"))) (EBinOp "==" (EFieldAccess (EVar "f") "matched") (EVar "InText"))) (ELit (LInt 0)) (EIf (EBinOp "||" (EApp (EVar "isPrimitive") (EVar "e")) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "e") "kind")) (EListLit (EVar "StdlibType") (EVar "StdlibInstance") (EVar "RemovedSyntax")))) (ELit (LInt 2)) (EIf (EFieldAccess (EVar "f") "converts") (ELit (LInt 0)) (EIf (EVar "otherwise") (ELit (LInt 1)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "rankOf" (TyFun (TyCon "Index") (TyFun (TyCon "Found") (TyTuple (TyTuple (TyCon "Int") (TyCon "Float") (TyCon "Int")) (TyTuple (TyCon "DocKind") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String") (TyCon "String"))))))
(DFunDef false "rankOf" ((PVar "index") (PVar "f")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "$core.index") (EFieldAccess (EMethodRef "index") "entries")) (EFieldAccess (EVar "f") "place"))) (DoLet false false (PVar "score") (EMatch (EFieldAccess (EVar "f") "matched") (arm (POr (PCon "Exact") (PCon "ForeignName" PWild)) () (ELit (LFloat 0.0))) (arm (PCon "InName") () (EBlock (DoLet false false (PVar "asked") (EBinOp "+" (EApp (EVar "intToFloat") (EFieldAccess (EFieldAccess (EVar "f") "tally") "inName")) (EBinOp "/" (EApp (EVar "intToFloat") (EFieldAccess (EFieldAccess (EVar "f") "tally") "inModule")) (ELit (LFloat 2.0))))) (DoLet false false (PVar "all") (EBinOp "+" (EApp (EApp (EVar "$core.index") (EFieldAccess (EMethodRef "index") "nameWords")) (EFieldAccess (EVar "f") "place")) (EFieldAccess (EFieldAccess (EVar "f") "tally") "inModule"))) (DoExpr (EBinOp "/" (EBinOp "*" (EFieldAccess (EFieldAccess (EVar "f") "tally") "score") (EVar "asked")) (EApp (EVar "intToFloat") (EDictApp "all")))))) (arm PWild () (EFieldAccess (EFieldAccess (EVar "f") "tally") "score")))) (DoLet false false (PVar "far") (EIf (EBinOp "==" (EFieldAccess (EVar "e") "module_") (EApp (EVar "Some") (ELit (LString "core")))) (ELit (LInt 0)) (ELit (LInt 1)))) (DoExpr (ETuple (ETuple (EApp (EApp (EVar "tierOf") (EVar "f")) (EVar "e")) (EApp (EMethodRef "negate") (EVar "score")) (EVar "far")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "module_") (EFieldAccess (EVar "e") "name") (EFieldAccess (EVar "e") "id"))))))
