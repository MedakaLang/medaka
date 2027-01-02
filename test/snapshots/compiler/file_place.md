# META
source_lines=904
stages=DESUGAR,MARK
# SOURCE
-- A file call's place, as the tree evaluator reads it.  `mdk_judge` and the
-- functions under it in runtime/medaka_rt.c state the rule and the reason for
-- each step (docs/design/HOST-AUTHORITY-DESIGN.md §14); this module follows
-- them function for function and must stay in step.  The runtime holds the
-- directory it judged and acts there.  The evaluator holds nothing, so it
-- decides only whether a call is admitted, and the call is then made by its
-- name: a place here is the text of a path with no link on it.

import eval.canonical_path.{canonPath, pathComponents, appendComponent, pathMax}
import support.util.{
  reverseL,
  joinWith,
  splitOnChar,
  startsWith,
  endsWith,
  anyList,
  allList,
  isEmptyL,
  initList,
}
import list.{last}
import string.{dropWhileEnd, trim}

-- One element of an authority as it was fixed.  A pattern has its directory
-- as its text reads, that directory's canonical path, and its stem.  An exact
-- element has its text, its canonical form, and that form taken as an entry's.
-- An element, or a pattern's directory, that led to nothing through a link
-- with no target has, last, the canonical form of the place the path pointed
-- at, which a read is judged by and which admits no write.
-- A part that could not be read is absent.
public export data Held =
  | HeldAll
  | HeldPattern (Option String) (Option String) String (Option String)
  | HeldExact (Option String) (Option String) (Option String) (Option String)

-- What an element, or an authority, says of a path: the place the call acts
-- at, or why it names none.  `Failed` is a failure of the host on the way,
-- with the host's token and what it says: no refusal, and no place either, so
-- the call is not made.  `Dangling` is a path that ends at a link, inside,
-- whose target is absent: no file to a read, and a refusal to a write.
-- `Outside` is a refusal by the path's text or by what lies in the element, and
-- `Strayed` one by where the element's own links led when it was fixed or lead
-- now.  `Unresolved` is a path with no text, which
-- names no place.  `Inexact` is a canonical form, or a link's target, whose
-- text holds U+FFFD, which is how the host answers a name that is not UTF-8, so
-- two such names can read the same.  A path's own text is exact: a U+FFFD in it
-- is that character in the name.
public export data Said =
  | At String
  | Outside
  | Strayed
  | Dangling
  | Unresolved
  | Inexact
  | Canonical
  | Failed String String

-- One authority: its elements as they are written, as they were fixed, and
-- whether it is the grant made at the call.
public export data Authority = Authority (List String) (List Held) Bool

-- `Admitted` is a call some authority holds to a place, and `Plain` one that
-- none does: each admits every path, or is the path's own text.
-- `Refused` carries the elements of the authority that refuses and why.
-- `ByCanonical` is a path the canonical form judges (`textSpecial`).
-- `HostFailed` is a walk the host failed, with its token and what it says:
-- the call fails so, since its name may lead where the walk never went.
public export data Judged =
  | Admitted
  | Plain
  | ByCanonical
  | Refused (List String) Said
  | HostFailed String String

-- The longest name of one directory entry (NAME_MAX).
nameMax : Int
nameMax = 255

-- The most links one walk follows (MDK_WALK_LINKS).
walkLinks : Int
walkLinks = 40

-- The directories one walk holds at once, the one it starts in included
-- (MDK_WALK_DEPTH).
walkDepth : Int
walkDepth = 128

fromRoot : List String -> String
fromRoot names = "/" ++ joinWith "/" names

-- `mdk_path_text`: [p] as an absolute path by its text alone, over [cwd] when
-- relative.  A `..` removes the name before it only while that name is one of
-- [cwd]'s own; any other `..` stays.
pathText : String -> String -> Option String
pathText cwd p =
  let own = if startsWith "/" p then [] else reverseL (pathComponents cwd)
  let count = listSize own
  let (stack, _, _) = foldNames (own, count, count) (pathComponents p)
  let text = fromRoot (reverseL stack)
  if stringByteLength text >= pathMax then None else Some text

listSize : List a -> Int
listSize xs = go 0 xs
  where
    go n [] = n
    go n (_ :: rest) = go (n + 1) rest

-- The names kept, innermost first, with how many they are and how many of
-- them are the working directory's own.
foldNames : (List String, Int, Int) -> List String -> (List String, Int, Int)
foldNames state [] = state
foldNames (stack, len, own) (name :: rest) =
  if name == ".." && len <= own then match stack
    [] => foldNames ([], 0, 0) rest
    _ :: below => foldNames (below, len - 1, len - 1) rest
  else
    foldNames (name :: stack, len + 1, own) rest

-- `mdk_text_beneath`: what follows the directory [root] in [text].
textBeneath : String -> String -> Option String
textBeneath text root =
  if root == "/" then
    Some (stringSlice 1 (stringLength text) text)
  else if text == root then
    Some ""
  else if startsWith "\{root}/" text then
    Some (stringSlice (stringLength root + 1) (stringLength text) text)
  else
    None

-- `mdk_text_names_directory`: the path ends in `/` or in the name `.`.
namesDirectory : String -> Bool
namesDirectory p = endsWith "/" p || p == "." || endsWith "/." p

-- `mdk_path_spelt`: how a path spells its last name, which is what the host
-- reads to decide whether a call on the path is one on an entry.  Its trailing
-- `/` aside, a path ends in a name, and `SpeltSlash` holds it without its `/`;
-- or it ends in `.` or `..`, or has no component, and names a directory by
-- itself.
public export data Spelt = SpeltName | SpeltSlash String | SpeltDots

-- Whether a path ends in a name, so that a call inspecting it looks at the
-- entry and not at what the entry leads to (`mdk_path_resolves_last`).
export
endsInName : String -> Bool
endsInName p = match spelt p
  SpeltName => True
  _ => False

export
spelt : String -> Spelt
spelt p =
  let stem = withoutSlashes p
  match optionOr "" (last (splitOnChar '/' stem))
    "" => SpeltDots
    "." => SpeltDots
    ".." => SpeltDots
    _ => if stem == p then SpeltName else SpeltSlash stem

withoutSlashes : String -> String
withoutSlashes p = dropWhileEnd (== '/') p

-- `mdk_text_special`: /proc, and the names /dev has for the process's own
-- descriptors.
textSpecial : String -> Bool
textSpecial t =
  anyList
    (dir => t == dir || startsWith "\{dir}/" t)
    ["/proc", "/dev/fd", "/dev/stdin", "/dev/stdout", "/dev/stderr"]

inexact : String -> Bool
inexact text = isSome (stringIndexOf "\u{FFFD}" text)

-- Whether the canonical form [canon] of an element written [written] may be
-- the form of another name.  One that is the element's own text is exact: the
-- walk to it finds no link, so the names on it are the ones written.
readInexact : Option String -> String -> Bool
readInexact written canon = inexact canon && written /= Some canon

-- [el] as an authority holds it.  [canon] gives a path's canonical form,
-- taken as an entry's when asked so; [cwd] is the working directory.
export
heldElement : (Bool -> String -> <FileRead | e> Option String) ->
  Option String ->
  String ->
  <FileRead | e> Held
heldElement canon cwd el =
  if stringByteLength el >= pathMax then
    -- `mdk_element_parse`: an element too long to be a path names no place.
    HeldExact None None None None
  else if endsWith "*" el then
    let concrete = stringSlice 0 (stringLength el - 1) el
    match reverseL (splitOnChar '/' concrete)
      [""] => HeldAll
      [] => HeldAll
      stem :: revDir =>
        let dirText = match revDir
          [] => "."
          _ =>
            let joined = joinWith "/" (reverseL revDir)
            if joined == "" then "/" else joined
        if stringByteLength stem > nameMax then
          HeldPattern None None stem None
        else
          let dir = canon False dirText
          HeldPattern
            (writtenText cwd dirText)
            dir
            stem
            (pointedFrom canon dir dirText)
  else if el == "" then
    HeldExact None None None None
  else
    let followed = canon False el
    HeldExact
      (writtenText cwd el)
      followed
      (canon True el)
      (pointedFrom canon followed el)

-- `mdk_pointed_place`, for a path whose canonical form is [form].
pointedFrom : (Bool -> String -> <FileRead | e> Option String) ->
  Option String ->
  String ->
  <FileRead | e> Option String
pointedFrom _ (Some _) _ = None
pointedFrom canon None path = do
  at <- linkEnd path
  canon False at

-- The text of a path made absolute over the working directory.
export
writtenText : Option String -> String -> Option String
writtenText cwd text =
  if startsWith "/" text then
    pathText "/" text
  else do
    dir <- cwd
    pathText dir text

-- The token a host error opens with, and what it says after its last `:`.
hostError : String -> (String, String)
hostError e = match splitOnChar ':' e
  token :: said :: rest => (token, trim (optionOr said (last (said :: rest))))
  _ => ("EIO", e)

failed : String -> Said
failed e =
  let (token, said) = hostError e
  Failed token said

-- What is at a path, its last name not followed.  `Unknown` is a name the
-- host could not look at, with its error: it is not known to be absent, and
-- may be a link.
data Kind = Absent | Link String | Directory | Other | Unknown String

kindOf : String -> <FileRead | e> Kind
kindOf p = match readLink p
  Ok target => Link target
  Err e =>
    let (token, _) = hostError e
    if token == "ENOENT" then
      Absent
    else if token /= "EINVAL" then
      Unknown e
    else match statFile p
      Ok (_, True, _, _) => Directory
      Ok _ => Other
      Err e2 => Unknown e2

-- `mdk_pointed_place`, before the canonical form is taken: the text a path
-- that goes through a link with no target has once each such link's target
-- stands in the link's place.  The links are read one at a time, each target
-- taken from its link's directory.  Absent when the path leads to a file, when
-- no link is on its way to nothing, and when it leads to nothing for another
-- reason than an absent name.
linkEnd : String -> <FileRead | e> Option String
linkEnd path = go 0 path
  where
    go links at =
      if at == "" || stringByteLength at >= pathMax then
        None
      else match (firstLost
        (if startsWith "/" at then "/" else ".")
        (pathComponents at))
        None => None
        Some (before, name, rest) => match kindOf (appendComponent before name)
          Absent => if links > 0 then Some at else None
          -- The name a target that is not UTF-8 reads as is another name.
          Link target if target /= ""
            && links < walkLinks
            && not (inexact target) =>
            go
              (links + 1)
              (joinWith
                "/"
                ((if startsWith "/" target then
                    target
                  else
                    "\{before}/\{target}")
                  :: rest))
          Link _ => None
          Directory => None
          Other => None
          Unknown _ => None

-- The first of [names], beneath [before], that leads to nothing: the path
-- before it, the name, and the names after it.
firstLost : String ->
  List String ->
  <FileRead | e> Option (String, String, List String)
firstLost _ [] = None
firstLost before (name :: rest) =
  let here = appendComponent before name
  if fileExists here then firstLost here rest else Some (before, name, rest)

-- `mdk_open_plain_dir`: whether every name on the absolute path [dir] is a
-- directory that is no link.  Each is looked at in turn from the root, so a
-- link on the way is found whether or not what it leads to exists.
-- `Missing` has the host's error.
data Plain = Held | Linked | Missing String

plainDir : String -> <FileRead | e> Plain
plainDir dir = go "/" (pathComponents dir)
  where
    go _ [] = Held
    go at (name :: rest) =
      let here = appendComponent at name
      if name == ".." then
        Missing "EINVAL: \{here}: Invalid argument"
      else match kindOf here
        Directory => go here rest
        Link _ => Linked
        Absent => Missing "ENOENT: \{here}: No such file or directory"
        Other => Missing "ENOTDIR: \{here}: Not a directory"
        Unknown e => Missing e

leadsTo : String -> String -> <FileRead | e> Bool
leadsTo written place = match canonicalizePath written
  Ok real => real == place
  Err _ => False

tooLong : Said
tooLong = Failed "ENAMETOOLONG" "File name too long"

-- What follows a link's target in the path: the runtime puts a `/` after the
-- target even when nothing is left, and that byte counts.
afterTarget : List String -> List String
afterTarget [] = [""]
afterTarget rest = rest

-- The bytes of the path whose parts, split on `/`, are [parts].
textBytes : List String -> Int
textBytes [] = 0
textBytes (part :: rest) = go (stringByteLength part) rest
  where
    go n [] = n
    go n (p :: more) = go (n + 1 + stringByteLength p) more

-- `mdk_walk_beneath`: what is left of the path is kept as its parts between
-- `/`, the empty ones and `.` included once a link's target has put them
-- there, so that its length is the length the runtime measures.  The names
-- entered beneath [root] are kept innermost first, and a `..` removes the
-- last of them.
walk : String -> List String -> Bool -> <FileRead | e> Said
walk root names entry = if textBytes names >= pathMax then tooLong else go [] 0 names False 0 False
  where
    go stack _ [] _ _ _ = At (placeText root stack)
    go stack depth ("" :: rest) asDir links fromLink =
      go stack depth rest asDir links fromLink
    go stack depth (name :: rest) asDir links fromLink =
      -- A name is the last when only `/` and `.` follow it.
      let isLast = allList (part => part == "" || part == ".") rest
      let here = placeText root (name :: stack)
      if stringByteLength name > nameMax then
        tooLong
      else if name == "." then
        go stack depth rest asDir links fromLink
      else if name == ".." then match stack
        [] => Strayed
        _ :: below => go below (depth - 1) rest asDir links fromLink
      else if isLast && entry && not asDir then
        At here
      else match kindOf here
        Absent =>
          if not isLast then
            Failed "ENOENT" "No such file or directory"
          else if fromLink then
            Dangling
          else
            At here
        Link target =>
          if inexact target then
            Inexact
          else if links >= walkLinks then
            Failed "ELOOP" "Too many levels of symbolic links"
          else if target == "" then
            Failed "ENOENT" "No such file or directory"
          else if startsWith "/" target then
            Strayed
          else if stringByteLength target + 1 + textBytes rest > pathMax then
            tooLong
          else
            go
              stack
              depth
              (splitOnChar '/' target ++ afterTarget rest)
              (asDir || isLast && namesDirectory target)
              (links + 1)
              (fromLink || isLast)
        Directory =>
          if isLast then
            At here
          else if depth + 1 >= walkDepth then
            tooLong
          else
            go (name :: stack) (depth + 1) rest asDir links fromLink
        Other => if isLast then At here else Failed "ENOTDIR" "Not a directory"
        Unknown e => failed e

placeText : String -> List String -> String
placeText root stack = go root (reverseL stack)
  where
    go dir [] = dir
    go dir (name :: rest) = go (appendComponent dir name) rest

dirName : String -> String
dirName text = match initList (pathComponents text)
  [] => "/"
  names => fromRoot names

baseName : String -> String
baseName text = optionOr "" (last (pathComponents text))

-- `mdk_place_named`: the name [canon] ends in, in the directory before it.
namedPlace : String -> <FileRead | e> Said
namedPlace canon = match plainDir (dirName canon)
  Held => At canon
  Linked => Strayed
  Missing e => failed e

-- What a call is: one on the entry its path names, and one that writes.
data Call = Call { onEntry : Bool, writes : Bool }

-- `mdk_exact_place`.  An element that led to nothing through a link with no
-- target is for a read at [pointed], and has no place for a write.
exactPlace : Held -> String -> Call -> <FileRead | e> Said
exactPlace (HeldExact written followed named pointed) text call =
  let entry = call.onEntry
  let byEntry = written == Some text || named == Some text
  if not (byEntry || followed == Some text) then
    Outside
  else match if entry && byEntry then named else followed
    Some canon => exactCanon written canon text entry
    None => match pointed
      None => Strayed
      Some canon if not call.writes => exactCanon written canon text entry
      Some canon => if namesNow text canon entry then Dangling else Strayed
exactPlace _ _ _ = Outside

exactCanon : Option String -> String -> String -> Bool -> <FileRead | e> Said
exactCanon written canon text entry =
  if textSpecial canon then
    if namesSpecial text canon entry then Canonical else Strayed
  else if readInexact written canon then
    Inexact
  else match namedPlace canon
    At place => exactAt place text entry
    -- The place cannot be walked to.  That is the element's answer only
    -- while the path still names the place: one that has come to name
    -- another place, or a file, is not this element's to answer for.
    Failed token said =>
      if text == canon || namesNow text canon entry then
        Failed token said
      else
        Strayed
    other => other

-- `mdk_names_now`: whether [text] names the place [canon] as it is read now:
-- by its canonical form, an entry's when [entry], or, where it goes through a
-- link with no target, by where it points.
namesNow : String -> String -> Bool -> <FileRead | e> Bool
namesNow text canon entry =
  if entry then
    baseName text == baseName canon && leadsNow (dirName text) (dirName canon)
  else
    leadsNow text canon

-- `namesNow` for a place `textSpecial` names.  A pipe, or a removed file that a
-- descriptor holds, has a canonical form there, the descriptor's link, which
-- `canonicalizePath` does not give and `canonPath` does.
namesSpecial : String -> String -> Bool -> <FileRead | e> Bool
namesSpecial text canon entry =
  if entry then
    baseName text == baseName canon
      && namesSpecial (dirName text) (dirName canon) False
  else
    let form = canonPath False text
    form == Some canon || pointedFrom canonPath form text == Some canon

leadsNow : String -> String -> <FileRead | e> Bool
leadsNow text canon = hasForm (optionOr text (linkEnd text)) canon

-- Whether [canon] is the canonical form of [at], as `mdk_canon_path` forms it.
hasForm : String -> String -> <FileRead | e> Bool
hasForm at canon = leadsTo at canon || namesAbsent at canon

-- The form of a path whose last names are absent: the deepest part of [at]
-- that resolves leads to the part of [canon] before the same names, of which
-- none is `..` and the first is absent.
namesAbsent : String -> String -> <FileRead | e> Bool
namesAbsent at canon = go (reverseL (pathComponents at)) (reverseL (pathComponents canon))
  where
    go (name :: before) (other :: canonBefore) =
      if name /= other || name == ".." then
        False
      else match canonicalizePath (fromRoot (reverseL before))
        Ok dir => dir == fromRoot (reverseL canonBefore) && absentIn dir name
        Err _ => go before canonBefore
    go _ _ = False

absentIn : String -> String -> <FileRead | e> Bool
absentIn dir name = match kindOf (appendComponent dir name)
  Absent => True
  Unknown _ => True
  Link _ => False
  Directory => False
  Other => False

-- Whether [text] names the entry [place] is: the same last name, in a
-- directory that leads to the one that holds the place.
sameEntry : String -> String -> <FileRead | e> Bool
sameEntry text place =
  baseName text == baseName place && leadsTo (dirName text) (dirName place)

exactAt : String -> String -> Bool -> <FileRead | e> Said
exactAt place text entry =
  let byOwnText = text == place
  if entry then
    if byOwnText || sameEntry text place then At place else Strayed
  else match kindOf place
    -- What the element led to is no link, so a link at its place was put
    -- there since the element was fixed.
    Link _ => Strayed
    Absent =>
      if byOwnText || sameEntry text place then
        At place
      -- The text is a link.  It is one with no target only while it still
      -- points at the place: a link pointed elsewhere since is not this
      -- element's to answer for.
      else if namesNow text place False then
        Dangling
      else
        Strayed
    -- The name cannot be looked at, in a directory that may not be searched:
    -- the host's reason, by the rule of a place that cannot be walked to.
    Unknown e =>
      if byOwnText || namesNow text place False then failed e else Strayed
    _ => if byOwnText || leadsTo text place then At place else Strayed

-- Whether a path's text, read as the checker reads it, climbs above its
-- element's directory, or out of the name a stem admits ([floor] 1).
climbs : Int -> List String -> Bool
climbs floor names = go 0 names
  where
    go _ [] = False
    go depth (name :: rest) =
      if name == ".." then
        depth - 1 < floor || go (depth - 1) rest
      else
        go (depth + 1) rest

-- `mdk_pattern_place_from`: [root] is the pattern's directory in the text,
-- as it is written or as the file system read it, and [dir] the latter, or for
-- a read the place the directory pointed at when a link led it to nothing.
patternPlaceFrom : Option String ->
  String ->
  Option String ->
  String ->
  String ->
  Call ->
  <FileRead | e> Said
patternPlaceFrom written root place stem text call = match textBeneath text root
  None => Outside
  Some rest =>
    let names = pathComponents rest
    let admitted = if rest == "" then stem == "" else startsWith stem rest
    if not admitted || climbs (if stem == "" then 0 else 1) names then
      Outside
    else match place
      None => Strayed
      Some dir => patternIn written root dir stem names call

patternIn : Option String ->
  String ->
  String ->
  String ->
  List String ->
  Call ->
  <FileRead | e> Said
patternIn written root dir stem names call =
  if textSpecial dir then
    if namesSpecial root dir False then Canonical else Strayed
  else if readInexact written dir then
    Inexact
  else if isEmptyL names && call.onEntry then
    ownEntry root dir True
  else match plainDir dir
    -- Where no directory is at the pattern's place, nothing yet or a
    -- file, the place is the pattern's entry for every call.
    Missing e =>
      let token = fst (hostError e)
      if isEmptyL names && (token == "ENOENT" || token == "ENOTDIR") then
        ownEntry root dir call.writes
      -- The directory cannot be opened.  That is the element's answer only
      -- while the written text still names it: a link pointed at another
      -- directory since, or replaced by one, is not this element's to
      -- answer for.
      else if root == dir || namesNow root dir False then
        failed e
      else
        Strayed
    Linked => Strayed
    Held =>
      if root /= dir && not (leadsTo root dir) then
        Strayed
      else
        beneathPattern dir stem names call.onEntry

-- The pattern's own directory as an entry: its name in the directory that
-- holds it.  The written text names that entry when a link led to the
-- directory above it, and not when its own last name is the link: then it is
-- a link with no target to a read that follows it, one not [strict], as long as
-- it points at the directory's place and nothing is there.
ownEntry : String -> String -> Bool -> <FileRead | e> Said
ownEntry root dir strict =
  if root == dir then
    namedPlace dir
  else match namedPlace dir
    -- The directory that holds the entry cannot be walked to.  That is the
    -- element's answer only while the written text still names the entry.
    Failed token said =>
      if namesNow root dir strict then Failed token said else Strayed
    At place =>
      if sameEntry root dir then
        At place
      else if not strict && absentAt place && namesNow root dir False then
        Dangling
      else
        Strayed
    other => other

absentAt : String -> <FileRead | e> Bool
absentAt place = match kindOf place
  Absent => True
  _ => False

beneathPattern : String -> String -> List String -> Bool -> <FileRead | e> Said
beneathPattern dir stem names entry =
  if stem == "" then
    walk dir names entry
  else match names
    [] => Outside
    -- Under a stem the first name is the last here, and is no link: the walk
    -- leaves it unread, so it is read now.
    [only] => match walk dir [only] True
      At here =>
        if entry then
          At here
        else match kindOf here
          Link _ => Strayed
          Unknown e => failed e
          _ => At here
      said => said
    first :: more =>
      if stringByteLength first > nameMax then
        tooLong
      else match kindOf (appendComponent dir first)
        Link _ => Strayed
        Directory => walk (appendComponent dir first) more entry
        Absent => Failed "ENOENT" "No such file or directory"
        Other => Failed "ENOTDIR" "Not a directory"
        Unknown e => failed e

-- `mdk_element_place`.
elementPlace : Held -> String -> Call -> <FileRead | e> Said
elementPlace element text call = match elementSaid element text call
  Strayed if linkless element => Outside
  said => said

-- An element with no link of its own lies where its text says, so what it
-- refuses rests on nothing outside an authority that admits that text.
linkless : Held -> Bool
linkless (HeldExact (Some written) (Some followed) _ _) = written == followed
linkless (HeldPattern (Some written) (Some dir) _ _) = written == dir
linkless _ = False

elementSaid : Held -> String -> Call -> <FileRead | e> Said
elementSaid HeldAll _ _ = Outside
elementSaid (HeldExact written followed named pointed) text call =
  exactPlace (HeldExact written followed named pointed) text call
elementSaid (HeldPattern written dir stem pointed) text call =
  let place = if call.writes || isSome dir then dir else pointed
  let byWritten = match written
    Some root => patternPlaceFrom written root place stem text call
    None => Outside
  let byDir = match dir
    Some root if refusing byWritten && written /= dir =>
      patternPlaceFrom written root dir stem text call
    _ => Outside
  match byDir
    Outside => byWritten
    said => said

refusing : Said -> Bool
refusing Outside = True
refusing Strayed = True
refusing _ = False

-- `mdk_said_take` over an authority's elements: a place before a failure of
-- the host, that before a place that cannot be told or a link with no
-- target, that before `Strayed`, and that before `Outside`.  With [vague],
-- [text] is over a working directory whose own text is inexact, and no place
-- can be told.
authoritySaid : Bool -> List Held -> String -> Call -> <FileRead | e> Said
authoritySaid vague elements text call = go Outside elements
  where
    go best [] = best
    go best (element :: rest) = match elementPlace element text call
      At _ if vague => go (better best Inexact) rest
      At place => At place
      Canonical => Canonical
      said => go (better best said) rest

better : Said -> Said -> Said
better (Failed token said) _ = Failed token said
better _ (Failed token said) = Failed token said
better Outside said = said
better Strayed said
  | not (refusing said) = said
better best _ = best

isAll : Held -> Bool
isAll HeldAll = True
isAll _ = False

-- `mdk_walk_stopped`: whether a walk that failed with the host's [token]
-- stopped at a name the host stops at too, so that the path, resolved by the
-- host, goes no further than the walk did.
export
walkStopped : String -> Bool
walkStopped token = elem token ["ENOENT", "ENOTDIR", "ELOOP", "EACCES"]

-- `mdk_bounds_refuse`: whether one of [bounds] refuses the path [text], or
-- cannot tell.
boundsRefuse : List (List Held) -> String -> Call -> <FileRead | e> Bool
boundsRefuse bounds text call = go bounds
  where
    go [] = False
    go (elements :: rest) =
      let refuses =
        if anyList isAll elements then
          False
        else match authoritySaid False elements text call
          Outside => True
          Strayed => True
          Inexact => True
          Failed token _ => not (walkStopped token)
          _ => False
      refuses || go rest

-- `mdk_fixed_leave`: an element of a bound entered inside [bounds], without
-- the forms read on a way they refuse.
export
heldWithin : Bool -> List (List Held) -> Held -> <FileRead | e> Held
heldWithin _ [] element = element
heldWithin _ _ HeldAll = HeldAll
heldWithin write bounds (HeldPattern written dir stem pointed) =
  let call = Call { onEntry = stem /= "", writes = write }
  -- A stem is judged as a name it begins: `.` and `..` are none.
  let name = if stem == "." || stem == ".." then "x" else ""
  let under root =
    if stem == "" then root else appendComponent root (stem ++ name)
  if leaves bounds written dir (map under written) call then
    HeldPattern written None stem None
  else
    HeldPattern written dir stem pointed
heldWithin write bounds (HeldExact written followed named pointed) =
  let call = Call { onEntry = False, writes = write }
  let gone = leaves bounds written followed written call
  -- The element taken as an entry has a way of its own, its last name not
  -- followed.
  let entryGone =
    if named == followed then
      gone
    else
      leaves bounds written named written { call | onEntry = True }
  HeldExact
    written
    (if gone then None else followed)
    (if entryGone then None else named)
    (if gone then None else pointed)

-- Whether the way from an element written [written] to its form [form] is one
-- that [bounds] refuse, judged on [text].  An element that is its own canonical
-- form has no link on its way, and is not walked.
leaves : List (List Held) ->
  Option String ->
  Option String ->
  Option String ->
  Call ->
  <FileRead | e> Bool
leaves bounds written form text call = match (written, text)
  (Some own, _) if form == written || textSpecial own => False
  (_, Some path) => boundsRefuse bounds path call
  _ => True

-- An exact element that is the path's own text checks nothing: the path is
-- what it names, whatever that leads to.
ownText : Option String -> String -> String -> String -> Bool
ownText cwd path text el =
  el /= ""
    && not (endsWith "*" el)
    && namesDirectory el == namesDirectory path
    && writtenText cwd el == Some text

-- whether a path's last name is judged as the entry it names, or as what it
-- leads to
public export data Leaf = AsEntry | Followed deriving (Eq)

-- `mdk_judge`: the authorities are asked in the order given, the grant made at
-- the call first and then the bounds from the innermost out.  Each that names a
-- place must name the same one.  The refusal names the first to say `Outside`,
-- and where none does the outermost of those that refuse, for the reason the
-- runtime states.
export
judge : String -> Leaf -> Bool -> List Authority -> <FileRead | e> Judged
judge path leaf write authorities =
  let cwd = toOption (canonicalizePath ".")
  let first = match authorities
    (Authority elements _ _) :: _ => elements
    [] => []
  let entry = if namesDirectory path then Followed else leaf
  match if path == "" then None else writtenText cwd path
    None => Refused first Unresolved
    Some text =>
      if textSpecial text then
        ByCanonical
      else
        askAll cwd path text entry write authorities

askAll : Option String ->
  String ->
  String ->
  Leaf ->
  Bool ->
  List Authority ->
  <FileRead | e> Judged
askAll cwd path text leaf write authorities = go unasked authorities
  where
    vague = not (startsWith "/" path) && any inexact cwd
    call = Call { onEntry = leaf == AsEntry, writes = write }
    go so [] = match (so.strayed, so.fault, so.held)
      (Some (elements, said), _, _) => Refused elements said
      _ if so.canonical => ByCanonical
      (None, Some (token, said), _) => HostFailed token said
      (None, None, Some _) => Admitted
      (None, None, None) => Plain
    go so ((Authority elements fixed own) :: rest) =
      if anyList isAll fixed
        || own && anyList (ownText cwd path text) elements then
        go so rest
      else match authoritySaid vague fixed text call
        Canonical => go { so | canonical = True } rest
        Failed token said => go (faulted token said so) rest
        At place => match so.held
          Some other if other /= place =>
            go { so | strayed = Some (elements, Strayed) } rest
          _ => go { so | held = Some place } rest
        -- A read at a link that leads to no file, inside what the authority
        -- admits, finds none: the host's answer for an absent file.  A write
        -- there is refused, since it would make the file through the link.
        Dangling if not write =>
          go (faulted "ENOENT" "No such file or directory" so) rest
        Outside => Refused elements Outside
        said => go { so | strayed = Some (elements, said) } rest

-- What the authorities asked so far say: the place they name, the first failure
-- of the host, whether the canonical form is to judge, and the last refusal by
-- where the path leads.
data Asked = Asked {
  held : Option String,
  fault : Option (String, String),
  canonical : Bool,
  strayed : Option (List String, Said),
}

unasked : Asked
unasked = Asked { held = None, fault = None, canonical = False, strayed = None }

faulted : String -> String -> Asked -> Asked
faulted token said so = match so.fault
  None => { so | fault = Some (token, said) }
  Some _ => so
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "canonical_path") ((mem "canonPath" false) (mem "pathComponents" false) (mem "appendComponent" false) (mem "pathMax" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinWith" false) (mem "splitOnChar" false) (mem "startsWith" false) (mem "endsWith" false) (mem "anyList" false) (mem "allList" false) (mem "isEmptyL" false) (mem "initList" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "dropWhileEnd" false) (mem "trim" false))))
(DData Public "Held" () ((variant "HeldAll" (ConPos)) (variant "HeldPattern" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (variant "HeldExact" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DData Public "Said" () ((variant "At" (ConPos (TyCon "String"))) (variant "Outside" (ConPos)) (variant "Strayed" (ConPos)) (variant "Dangling" (ConPos)) (variant "Unresolved" (ConPos)) (variant "Inexact" (ConPos)) (variant "Canonical" (ConPos)) (variant "Failed" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "Authority" () ((variant "Authority" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Held")) (TyCon "Bool")))) ())
(DData Public "Judged" () ((variant "Admitted" (ConPos)) (variant "Plain" (ConPos)) (variant "ByCanonical" (ConPos)) (variant "Refused" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "Said"))) (variant "HostFailed" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "nameMax" (TyCon "Int"))
(DFunDef false "nameMax" () (ELit (LInt 255)))
(DTypeSig false "walkLinks" (TyCon "Int"))
(DFunDef false "walkLinks" () (ELit (LInt 40)))
(DTypeSig false "walkDepth" (TyCon "Int"))
(DFunDef false "walkDepth" () (ELit (LInt 128)))
(DTypeSig false "fromRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "fromRoot" ((PVar "names")) (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "names"))))
(DTypeSig false "pathText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathText" ((PVar "cwd") (PVar "p")) (EBlock (DoLet false false (PVar "own") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (EListLit) (EApp (EVar "reverseL") (EApp (EVar "pathComponents") (EVar "cwd"))))) (DoLet false false (PVar "count") (EApp (EVar "listSize") (EVar "own"))) (DoLet false false (PTuple (PVar "stack") PWild PWild) (EApp (EApp (EVar "foldNames") (ETuple (EVar "own") (EVar "count") (EVar "count"))) (EApp (EVar "pathComponents") (EVar "p")))) (DoLet false false (PVar "text") (EApp (EVar "fromRoot") (EApp (EVar "reverseL") (EVar "stack")))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "stringByteLength") (EVar "text")) (EVar "pathMax")) (EVar "None") (EApp (EVar "Some") (EVar "text"))))))
(DTypeSig false "listSize" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "listSize" ((PVar "xs")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PList)) (EVar "n")) (clause ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "xs"))))
(DTypeSig false "foldNames" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyCon "Int")))))
(DFunDef false "foldNames" ((PVar "state") (PList)) (EVar "state"))
(DFunDef false "foldNames" ((PTuple (PVar "stack") (PVar "len") (PVar "own")) (PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "name") (ELit (LString ".."))) (EBinOp "<=" (EVar "len") (EVar "own"))) (EMatch (EVar "stack") (arm (PList) () (EApp (EApp (EVar "foldNames") (ETuple (EListLit) (ELit (LInt 0)) (ELit (LInt 0)))) (EVar "rest"))) (arm (PCons PWild (PVar "below")) () (EApp (EApp (EVar "foldNames") (ETuple (EVar "below") (EBinOp "-" (EVar "len") (ELit (LInt 1))) (EBinOp "-" (EVar "len") (ELit (LInt 1))))) (EVar "rest")))) (EApp (EApp (EVar "foldNames") (ETuple (EBinOp "::" (EVar "name") (EVar "stack")) (EBinOp "+" (EVar "len") (ELit (LInt 1))) (EVar "own"))) (EVar "rest"))))
(DTypeSig false "textBeneath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textBeneath" ((PVar "text") (PVar "root")) (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (EIf (EBinOp "==" (EVar "text") (EVar "root")) (EApp (EVar "Some") (ELit (LString ""))) (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "root")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (EVar "None")))))
(DTypeSig false "namesDirectory" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "namesDirectory" ((PVar "p")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "p")) (EBinOp "==" (EVar "p") (ELit (LString ".")))) (EApp (EApp (EVar "endsWith") (ELit (LString "/."))) (EVar "p"))))
(DData Public "Spelt" () ((variant "SpeltName" (ConPos)) (variant "SpeltSlash" (ConPos (TyCon "String"))) (variant "SpeltDots" (ConPos))) ())
(DTypeSig true "endsInName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsInName" ((PVar "p")) (EMatch (EApp (EVar "spelt") (EVar "p")) (arm (PCon "SpeltName") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "spelt" (TyFun (TyCon "String") (TyCon "Spelt")))
(DFunDef false "spelt" ((PVar "p")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "withoutSlashes") (EVar "p"))) (DoExpr (EMatch (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "stem")))) (arm (PLit (LString "")) () (EVar "SpeltDots")) (arm (PLit (LString ".")) () (EVar "SpeltDots")) (arm (PLit (LString "..")) () (EVar "SpeltDots")) (arm PWild () (EIf (EBinOp "==" (EVar "stem") (EVar "p")) (EVar "SpeltName") (EApp (EVar "SpeltSlash") (EVar "stem"))))))))
(DTypeSig false "withoutSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutSlashes" ((PVar "p")) (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "/"))))) (EVar "p")))
(DTypeSig false "textSpecial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "textSpecial" ((PVar "t")) (EApp (EApp (EVar "anyList") (ELam ((PVar "dir")) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "dir")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "t"))))) (EListLit (ELit (LString "/proc")) (ELit (LString "/dev/fd")) (ELit (LString "/dev/stdin")) (ELit (LString "/dev/stdout")) (ELit (LString "/dev/stderr")))))
(DTypeSig false "inexact" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inexact" ((PVar "text")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "�"))) (EVar "text"))))
(DTypeSig false "readInexact" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "readInexact" ((PVar "written") (PVar "canon")) (EBinOp "&&" (EApp (EVar "inexact") (EVar "canon")) (EBinOp "/=" (EVar "written") (EApp (EVar "Some") (EVar "canon")))))
(DTypeSig true "heldElement" (TyFun (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Held"))))))
(DFunDef false "heldElement" ((PVar "canon") (PVar "cwd") (PVar "el")) (EIf (EBinOp ">=" (EApp (EVar "stringByteLength") (EVar "el")) (EVar "pathMax")) (EApp (EApp (EApp (EApp (EVar "HeldExact") (EVar "None")) (EVar "None")) (EVar "None")) (EVar "None")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "el")) (EBlock (DoLet false false (PVar "concrete") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "el")) (ELit (LInt 1)))) (EVar "el"))) (DoExpr (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "concrete"))) (arm (PList (PLit (LString ""))) () (EVar "HeldAll")) (arm (PList) () (EVar "HeldAll")) (arm (PCons (PVar "stem") (PVar "revDir")) () (EBlock (DoLet false false (PVar "dirText") (EMatch (EVar "revDir") (arm (PList) () (ELit (LString "."))) (arm PWild () (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EApp (EVar "reverseL") (EVar "revDir")))) (DoExpr (EIf (EBinOp "==" (EVar "joined") (ELit (LString ""))) (ELit (LString "/")) (EVar "joined"))))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "stringByteLength") (EVar "stem")) (EVar "nameMax")) (EApp (EApp (EApp (EApp (EVar "HeldPattern") (EVar "None")) (EVar "None")) (EVar "stem")) (EVar "None")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "canon") (EVar "False")) (EVar "dirText"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HeldPattern") (EApp (EApp (EVar "writtenText") (EVar "cwd")) (EVar "dirText"))) (EVar "dir")) (EVar "stem")) (EApp (EApp (EApp (EVar "pointedFrom") (EVar "canon")) (EVar "dir")) (EVar "dirText")))))))))))) (EIf (EBinOp "==" (EVar "el") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "HeldExact") (EVar "None")) (EVar "None")) (EVar "None")) (EVar "None")) (EBlock (DoLet false false (PVar "followed") (EApp (EApp (EVar "canon") (EVar "False")) (EVar "el"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HeldExact") (EApp (EApp (EVar "writtenText") (EVar "cwd")) (EVar "el"))) (EVar "followed")) (EApp (EApp (EVar "canon") (EVar "True")) (EVar "el"))) (EApp (EApp (EApp (EVar "pointedFrom") (EVar "canon")) (EVar "followed")) (EVar "el")))))))))
(DTypeSig false "pointedFrom" (TyFun (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "pointedFrom" (PWild (PCon "Some" PWild) PWild) (EVar "None"))
(DFunDef false "pointedFrom" ((PVar "canon") (PCon "None") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "linkEnd") (EVar "path"))) (ELam ((PVar "at")) (EApp (EApp (EVar "canon") (EVar "False")) (EVar "at")))))
(DTypeSig true "writtenText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "writtenText" ((PVar "cwd") (PVar "text")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "text")) (EApp (EApp (EVar "pathText") (ELit (LString "/"))) (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EVar "cwd")) (ELam ((PVar "dir")) (EApp (EApp (EVar "pathText") (EVar "dir")) (EVar "text"))))))
(DTypeSig false "hostError" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "hostError" ((PVar "e")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar ":"))) (EVar "e")) (arm (PCons (PVar "token") (PCons (PVar "said") (PVar "rest"))) () (ETuple (EVar "token") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "said")) (EApp (EVar "last") (EBinOp "::" (EVar "said") (EVar "rest"))))))) (arm PWild () (ETuple (ELit (LString "EIO")) (EVar "e")))))
(DTypeSig false "failed" (TyFun (TyCon "String") (TyCon "Said")))
(DFunDef false "failed" ((PVar "e")) (EBlock (DoLet false false (PTuple (PVar "token") (PVar "said")) (EApp (EVar "hostError") (EVar "e"))) (DoExpr (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")))))
(DData Private "Kind" () ((variant "Absent" (ConPos)) (variant "Link" (ConPos (TyCon "String"))) (variant "Directory" (ConPos)) (variant "Other" (ConPos)) (variant "Unknown" (ConPos (TyCon "String")))) ())
(DTypeSig false "kindOf" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Kind"))))
(DFunDef false "kindOf" ((PVar "p")) (EMatch (EApp (EVar "readLink") (EVar "p")) (arm (PCon "Ok" (PVar "target")) () (EApp (EVar "Link") (EVar "target"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "token") PWild) (EApp (EVar "hostError") (EVar "e"))) (DoExpr (EIf (EBinOp "==" (EVar "token") (ELit (LString "ENOENT"))) (EVar "Absent") (EIf (EBinOp "/=" (EVar "token") (ELit (LString "EINVAL"))) (EApp (EVar "Unknown") (EVar "e")) (EMatch (EApp (EVar "statFile") (EVar "p")) (arm (PCon "Ok" (PTuple PWild (PCon "True") PWild PWild)) () (EVar "Directory")) (arm (PCon "Ok" PWild) () (EVar "Other")) (arm (PCon "Err" (PVar "e2")) () (EApp (EVar "Unknown") (EVar "e2")))))))))))
(DTypeSig false "linkEnd" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "linkEnd" ((PVar "path")) (ELetGroup ((lgb "go" (clause ((PVar "links") (PVar "at")) (EIf (EBinOp "||" (EBinOp "==" (EVar "at") (ELit (LString ""))) (EBinOp ">=" (EApp (EVar "stringByteLength") (EVar "at")) (EVar "pathMax"))) (EVar "None") (EMatch (EApp (EApp (EVar "firstLost") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "at")) (ELit (LString "/")) (ELit (LString ".")))) (EApp (EVar "pathComponents") (EVar "at"))) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PVar "before") (PVar "name") (PVar "rest"))) () (EMatch (EApp (EVar "kindOf") (EApp (EApp (EVar "appendComponent") (EVar "before")) (EVar "name"))) (arm (PCon "Absent") () (EIf (EBinOp ">" (EVar "links") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "at")) (EVar "None"))) (arm (PCon "Link" (PVar "target")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "target") (ELit (LString ""))) (EBinOp "<" (EVar "links") (EVar "walkLinks"))) (EApp (EVar "not") (EApp (EVar "inexact") (EVar "target")))))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "links") (ELit (LInt 1)))) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EBinOp "::" (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "target")) (EVar "target") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EVar "rest"))))) (arm (PCon "Link" PWild) () (EVar "None")) (arm (PCon "Directory") () (EVar "None")) (arm (PCon "Other") () (EVar "None")) (arm (PCon "Unknown" PWild) () (EVar "None"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "path"))))
(DTypeSig false "firstLost" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "firstLost" (PWild (PList)) (EVar "None"))
(DFunDef false "firstLost" ((PVar "before") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "appendComponent") (EVar "before")) (EVar "name"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "here")) (EApp (EApp (EVar "firstLost") (EVar "here")) (EVar "rest")) (EApp (EVar "Some") (ETuple (EVar "before") (EVar "name") (EVar "rest")))))))
(DData Private "Plain" () ((variant "Held" (ConPos)) (variant "Linked" (ConPos)) (variant "Missing" (ConPos (TyCon "String")))) ())
(DTypeSig false "plainDir" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Plain"))))
(DFunDef false "plainDir" ((PVar "dir")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "Held")) (clause ((PVar "at") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "appendComponent") (EVar "at")) (EVar "name"))) (DoExpr (EIf (EBinOp "==" (EVar "name") (ELit (LString ".."))) (EApp (EVar "Missing") (EBinOp "++" (EBinOp "++" (ELit (LString "EINVAL: ")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ": Invalid argument")))) (EMatch (EApp (EVar "kindOf") (EVar "here")) (arm (PCon "Directory") () (EApp (EApp (EVar "go") (EVar "here")) (EVar "rest"))) (arm (PCon "Link" PWild) () (EVar "Linked")) (arm (PCon "Absent") () (EApp (EVar "Missing") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ": No such file or directory"))))) (arm (PCon "Other") () (EApp (EVar "Missing") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ": Not a directory"))))) (arm (PCon "Unknown" (PVar "e")) () (EApp (EVar "Missing") (EVar "e")))))))))) (EApp (EApp (EVar "go") (ELit (LString "/"))) (EApp (EVar "pathComponents") (EVar "dir")))))
(DTypeSig false "leadsTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "leadsTo" ((PVar "written") (PVar "place")) (EMatch (EApp (EVar "canonicalizePath") (EVar "written")) (arm (PCon "Ok" (PVar "real")) () (EBinOp "==" (EVar "real") (EVar "place"))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "tooLong" (TyCon "Said"))
(DFunDef false "tooLong" () (EApp (EApp (EVar "Failed") (ELit (LString "ENAMETOOLONG"))) (ELit (LString "File name too long"))))
(DTypeSig false "afterTarget" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "afterTarget" ((PList)) (EListLit (ELit (LString ""))))
(DFunDef false "afterTarget" ((PVar "rest")) (EVar "rest"))
(DTypeSig false "textBytes" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))
(DFunDef false "textBytes" ((PList)) (ELit (LInt 0)))
(DFunDef false "textBytes" ((PCons (PVar "part") (PVar "rest"))) (ELetGroup ((lgb "go" (clause ((PVar "n") (PList)) (EVar "n")) (clause ((PVar "n") (PCons (PVar "p") (PVar "more"))) (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EApp (EVar "stringByteLength") (EVar "p")))) (EVar "more"))))) (EApp (EApp (EVar "go") (EApp (EVar "stringByteLength") (EVar "part"))) (EVar "rest"))))
(DTypeSig false "walk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "walk" ((PVar "root") (PVar "names") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PVar "stack") PWild (PList) PWild PWild PWild) (EApp (EVar "At") (EApp (EApp (EVar "placeText") (EVar "root")) (EVar "stack")))) (clause ((PVar "stack") (PVar "depth") (PCons (PLit (LString "")) (PVar "rest")) (PVar "asDir") (PVar "links") (PVar "fromLink")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "stack")) (EVar "depth")) (EVar "rest")) (EVar "asDir")) (EVar "links")) (EVar "fromLink"))) (clause ((PVar "stack") (PVar "depth") (PCons (PVar "name") (PVar "rest")) (PVar "asDir") (PVar "links") (PVar "fromLink")) (EBlock (DoLet false false (PVar "isLast") (EApp (EApp (EVar "allList") (ELam ((PVar "part")) (EBinOp "||" (EBinOp "==" (EVar "part") (ELit (LString ""))) (EBinOp "==" (EVar "part") (ELit (LString ".")))))) (EVar "rest"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "placeText") (EVar "root")) (EBinOp "::" (EVar "name") (EVar "stack")))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "stringByteLength") (EVar "name")) (EVar "nameMax")) (EVar "tooLong") (EIf (EBinOp "==" (EVar "name") (ELit (LString "."))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "stack")) (EVar "depth")) (EVar "rest")) (EVar "asDir")) (EVar "links")) (EVar "fromLink")) (EIf (EBinOp "==" (EVar "name") (ELit (LString ".."))) (EMatch (EVar "stack") (arm (PList) () (EVar "Strayed")) (arm (PCons PWild (PVar "below")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "below")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EVar "asDir")) (EVar "links")) (EVar "fromLink")))) (EIf (EBinOp "&&" (EBinOp "&&" (EVar "isLast") (EVar "entry")) (EApp (EVar "not") (EVar "asDir"))) (EApp (EVar "At") (EVar "here")) (EMatch (EApp (EVar "kindOf") (EVar "here")) (arm (PCon "Absent") () (EIf (EApp (EVar "not") (EVar "isLast")) (EApp (EApp (EVar "Failed") (ELit (LString "ENOENT"))) (ELit (LString "No such file or directory"))) (EIf (EVar "fromLink") (EVar "Dangling") (EApp (EVar "At") (EVar "here"))))) (arm (PCon "Link" (PVar "target")) () (EIf (EApp (EVar "inexact") (EVar "target")) (EVar "Inexact") (EIf (EBinOp ">=" (EVar "links") (EVar "walkLinks")) (EApp (EApp (EVar "Failed") (ELit (LString "ELOOP"))) (ELit (LString "Too many levels of symbolic links"))) (EIf (EBinOp "==" (EVar "target") (ELit (LString ""))) (EApp (EApp (EVar "Failed") (ELit (LString "ENOENT"))) (ELit (LString "No such file or directory"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "target")) (EVar "Strayed") (EIf (EBinOp ">" (EBinOp "+" (EBinOp "+" (EApp (EVar "stringByteLength") (EVar "target")) (ELit (LInt 1))) (EApp (EVar "textBytes") (EVar "rest"))) (EVar "pathMax")) (EVar "tooLong") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "stack")) (EVar "depth")) (EBinOp "++" (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "target")) (EApp (EVar "afterTarget") (EVar "rest")))) (EBinOp "||" (EVar "asDir") (EBinOp "&&" (EVar "isLast") (EApp (EVar "namesDirectory") (EVar "target"))))) (EBinOp "+" (EVar "links") (ELit (LInt 1)))) (EBinOp "||" (EVar "fromLink") (EVar "isLast"))))))))) (arm (PCon "Directory") () (EIf (EVar "isLast") (EApp (EVar "At") (EVar "here")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "depth") (ELit (LInt 1))) (EVar "walkDepth")) (EVar "tooLong") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "name") (EVar "stack"))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EVar "asDir")) (EVar "links")) (EVar "fromLink"))))) (arm (PCon "Other") () (EIf (EVar "isLast") (EApp (EVar "At") (EVar "here")) (EApp (EApp (EVar "Failed") (ELit (LString "ENOTDIR"))) (ELit (LString "Not a directory"))))) (arm (PCon "Unknown" (PVar "e")) () (EApp (EVar "failed") (EVar "e"))))))))))))) (EIf (EBinOp ">=" (EApp (EVar "textBytes") (EVar "names")) (EVar "pathMax")) (EVar "tooLong") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EListLit)) (ELit (LInt 0))) (EVar "names")) (EVar "False")) (ELit (LInt 0))) (EVar "False")))))
(DTypeSig false "placeText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "placeText" ((PVar "root") (PVar "stack")) (ELetGroup ((lgb "go" (clause ((PVar "dir") (PList)) (EVar "dir")) (clause ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "name"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "root")) (EApp (EVar "reverseL") (EVar "stack")))))
(DTypeSig false "dirName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirName" ((PVar "text")) (EMatch (EApp (EVar "initList") (EApp (EVar "pathComponents") (EVar "text"))) (arm (PList) () (ELit (LString "/"))) (arm (PVar "names") () (EApp (EVar "fromRoot") (EVar "names")))))
(DTypeSig false "baseName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "baseName" ((PVar "text")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EApp (EVar "pathComponents") (EVar "text")))))
(DTypeSig false "namedPlace" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))
(DFunDef false "namedPlace" ((PVar "canon")) (EMatch (EApp (EVar "plainDir") (EApp (EVar "dirName") (EVar "canon"))) (arm (PCon "Held") () (EApp (EVar "At") (EVar "canon"))) (arm (PCon "Linked") () (EVar "Strayed")) (arm (PCon "Missing" (PVar "e")) () (EApp (EVar "failed") (EVar "e")))))
(DData Private "Call" () ((variant "Call" (ConNamed (field "onEntry" (TyCon "Bool")) (field "writes" (TyCon "Bool"))))) ())
(DTypeSig false "exactPlace" (TyFun (TyCon "Held") (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "exactPlace" ((PCon "HeldExact" (PVar "written") (PVar "followed") (PVar "named") (PVar "pointed")) (PVar "text") (PVar "call")) (EBlock (DoLet false false (PVar "entry") (EFieldAccess (EVar "call") "onEntry")) (DoLet false false (PVar "byEntry") (EBinOp "||" (EBinOp "==" (EVar "written") (EApp (EVar "Some") (EVar "text"))) (EBinOp "==" (EVar "named") (EApp (EVar "Some") (EVar "text"))))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "||" (EVar "byEntry") (EBinOp "==" (EVar "followed") (EApp (EVar "Some") (EVar "text"))))) (EVar "Outside") (EMatch (EIf (EBinOp "&&" (EVar "entry") (EVar "byEntry")) (EVar "named") (EVar "followed")) (arm (PCon "Some" (PVar "canon")) () (EApp (EApp (EApp (EApp (EVar "exactCanon") (EVar "written")) (EVar "canon")) (EVar "text")) (EVar "entry"))) (arm (PCon "None") () (EMatch (EVar "pointed") (arm (PCon "None") () (EVar "Strayed")) (arm (PCon "Some" (PVar "canon")) ((GBool (EApp (EVar "not") (EFieldAccess (EVar "call") "writes")))) (EApp (EApp (EApp (EApp (EVar "exactCanon") (EVar "written")) (EVar "canon")) (EVar "text")) (EVar "entry"))) (arm (PCon "Some" (PVar "canon")) () (EIf (EApp (EApp (EApp (EVar "namesNow") (EVar "text")) (EVar "canon")) (EVar "entry")) (EVar "Dangling") (EVar "Strayed"))))))))))
(DFunDef false "exactPlace" (PWild PWild PWild) (EVar "Outside"))
(DTypeSig false "exactCanon" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))
(DFunDef false "exactCanon" ((PVar "written") (PVar "canon") (PVar "text") (PVar "entry")) (EIf (EApp (EVar "textSpecial") (EVar "canon")) (EIf (EApp (EApp (EApp (EVar "namesSpecial") (EVar "text")) (EVar "canon")) (EVar "entry")) (EVar "Canonical") (EVar "Strayed")) (EIf (EApp (EApp (EVar "readInexact") (EVar "written")) (EVar "canon")) (EVar "Inexact") (EMatch (EApp (EVar "namedPlace") (EVar "canon")) (arm (PCon "At" (PVar "place")) () (EApp (EApp (EApp (EVar "exactAt") (EVar "place")) (EVar "text")) (EVar "entry"))) (arm (PCon "Failed" (PVar "token") (PVar "said")) () (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (EVar "canon")) (EApp (EApp (EApp (EVar "namesNow") (EVar "text")) (EVar "canon")) (EVar "entry"))) (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")) (EVar "Strayed"))) (arm (PVar "other") () (EVar "other"))))))
(DTypeSig false "namesNow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))))
(DFunDef false "namesNow" ((PVar "text") (PVar "canon") (PVar "entry")) (EIf (EVar "entry") (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseName") (EVar "text")) (EApp (EVar "baseName") (EVar "canon"))) (EApp (EApp (EVar "leadsNow") (EApp (EVar "dirName") (EVar "text"))) (EApp (EVar "dirName") (EVar "canon")))) (EApp (EApp (EVar "leadsNow") (EVar "text")) (EVar "canon"))))
(DTypeSig false "namesSpecial" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))))
(DFunDef false "namesSpecial" ((PVar "text") (PVar "canon") (PVar "entry")) (EIf (EVar "entry") (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseName") (EVar "text")) (EApp (EVar "baseName") (EVar "canon"))) (EApp (EApp (EApp (EVar "namesSpecial") (EApp (EVar "dirName") (EVar "text"))) (EApp (EVar "dirName") (EVar "canon"))) (EVar "False"))) (EBlock (DoLet false false (PVar "form") (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "text"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "form") (EApp (EVar "Some") (EVar "canon"))) (EBinOp "==" (EApp (EApp (EApp (EVar "pointedFrom") (EVar "canonPath")) (EVar "form")) (EVar "text")) (EApp (EVar "Some") (EVar "canon"))))))))
(DTypeSig false "leadsNow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "leadsNow" ((PVar "text") (PVar "canon")) (EApp (EApp (EVar "hasForm") (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EVar "linkEnd") (EVar "text")))) (EVar "canon")))
(DTypeSig false "hasForm" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "hasForm" ((PVar "at") (PVar "canon")) (EBinOp "||" (EApp (EApp (EVar "leadsTo") (EVar "at")) (EVar "canon")) (EApp (EApp (EVar "namesAbsent") (EVar "at")) (EVar "canon"))))
(DTypeSig false "namesAbsent" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "namesAbsent" ((PVar "at") (PVar "canon")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "name") (PVar "before")) (PCons (PVar "other") (PVar "canonBefore"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "name") (EVar "other")) (EBinOp "==" (EVar "name") (ELit (LString "..")))) (EVar "False") (EMatch (EApp (EVar "canonicalizePath") (EApp (EVar "fromRoot") (EApp (EVar "reverseL") (EVar "before")))) (arm (PCon "Ok" (PVar "dir")) () (EBinOp "&&" (EBinOp "==" (EVar "dir") (EApp (EVar "fromRoot") (EApp (EVar "reverseL") (EVar "canonBefore")))) (EApp (EApp (EVar "absentIn") (EVar "dir")) (EVar "name")))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "go") (EVar "before")) (EVar "canonBefore")))))) (clause (PWild PWild) (EVar "False")))) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EApp (EVar "pathComponents") (EVar "at")))) (EApp (EVar "reverseL") (EApp (EVar "pathComponents") (EVar "canon"))))))
(DTypeSig false "absentIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "absentIn" ((PVar "dir") (PVar "name")) (EMatch (EApp (EVar "kindOf") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "name"))) (arm (PCon "Absent") () (EVar "True")) (arm (PCon "Unknown" PWild) () (EVar "True")) (arm (PCon "Link" PWild) () (EVar "False")) (arm (PCon "Directory") () (EVar "False")) (arm (PCon "Other") () (EVar "False"))))
(DTypeSig false "sameEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "sameEntry" ((PVar "text") (PVar "place")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseName") (EVar "text")) (EApp (EVar "baseName") (EVar "place"))) (EApp (EApp (EVar "leadsTo") (EApp (EVar "dirName") (EVar "text"))) (EApp (EVar "dirName") (EVar "place")))))
(DTypeSig false "exactAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "exactAt" ((PVar "place") (PVar "text") (PVar "entry")) (EBlock (DoLet false false (PVar "byOwnText") (EBinOp "==" (EVar "text") (EVar "place"))) (DoExpr (EIf (EVar "entry") (EIf (EBinOp "||" (EVar "byOwnText") (EApp (EApp (EVar "sameEntry") (EVar "text")) (EVar "place"))) (EApp (EVar "At") (EVar "place")) (EVar "Strayed")) (EMatch (EApp (EVar "kindOf") (EVar "place")) (arm (PCon "Link" PWild) () (EVar "Strayed")) (arm (PCon "Absent") () (EIf (EBinOp "||" (EVar "byOwnText") (EApp (EApp (EVar "sameEntry") (EVar "text")) (EVar "place"))) (EApp (EVar "At") (EVar "place")) (EIf (EApp (EApp (EApp (EVar "namesNow") (EVar "text")) (EVar "place")) (EVar "False")) (EVar "Dangling") (EVar "Strayed")))) (arm (PCon "Unknown" (PVar "e")) () (EIf (EBinOp "||" (EVar "byOwnText") (EApp (EApp (EApp (EVar "namesNow") (EVar "text")) (EVar "place")) (EVar "False"))) (EApp (EVar "failed") (EVar "e")) (EVar "Strayed"))) (arm PWild () (EIf (EBinOp "||" (EVar "byOwnText") (EApp (EApp (EVar "leadsTo") (EVar "text")) (EVar "place"))) (EApp (EVar "At") (EVar "place")) (EVar "Strayed"))))))))
(DTypeSig false "climbs" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "climbs" ((PVar "floor") (PVar "names")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "depth") (PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (ELit (LString ".."))) (EBinOp "||" (EBinOp "<" (EBinOp "-" (EVar "depth") (ELit (LInt 1))) (EVar "floor")) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "names"))))
(DTypeSig false "patternPlaceFrom" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))))
(DFunDef false "patternPlaceFrom" ((PVar "written") (PVar "root") (PVar "place") (PVar "stem") (PVar "text") (PVar "call")) (EMatch (EApp (EApp (EVar "textBeneath") (EVar "text")) (EVar "root")) (arm (PCon "None") () (EVar "Outside")) (arm (PCon "Some" (PVar "rest")) () (EBlock (DoLet false false (PVar "names") (EApp (EVar "pathComponents") (EVar "rest"))) (DoLet false false (PVar "admitted") (EIf (EBinOp "==" (EVar "rest") (ELit (LString ""))) (EBinOp "==" (EVar "stem") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (EVar "stem")) (EVar "rest")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EVar "admitted")) (EApp (EApp (EVar "climbs") (EIf (EBinOp "==" (EVar "stem") (ELit (LString ""))) (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "names"))) (EVar "Outside") (EMatch (EVar "place") (arm (PCon "None") () (EVar "Strayed")) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patternIn") (EVar "written")) (EVar "root")) (EVar "dir")) (EVar "stem")) (EVar "names")) (EVar "call"))))))))))
(DTypeSig false "patternIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))))
(DFunDef false "patternIn" ((PVar "written") (PVar "root") (PVar "dir") (PVar "stem") (PVar "names") (PVar "call")) (EIf (EApp (EVar "textSpecial") (EVar "dir")) (EIf (EApp (EApp (EApp (EVar "namesSpecial") (EVar "root")) (EVar "dir")) (EVar "False")) (EVar "Canonical") (EVar "Strayed")) (EIf (EApp (EApp (EVar "readInexact") (EVar "written")) (EVar "dir")) (EVar "Inexact") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "names")) (EFieldAccess (EVar "call") "onEntry")) (EApp (EApp (EApp (EVar "ownEntry") (EVar "root")) (EVar "dir")) (EVar "True")) (EMatch (EApp (EVar "plainDir") (EVar "dir")) (arm (PCon "Missing" (PVar "e")) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "fst") (EApp (EVar "hostError") (EVar "e")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "names")) (EBinOp "||" (EBinOp "==" (EVar "token") (ELit (LString "ENOENT"))) (EBinOp "==" (EVar "token") (ELit (LString "ENOTDIR"))))) (EApp (EApp (EApp (EVar "ownEntry") (EVar "root")) (EVar "dir")) (EFieldAccess (EVar "call") "writes")) (EIf (EBinOp "||" (EBinOp "==" (EVar "root") (EVar "dir")) (EApp (EApp (EApp (EVar "namesNow") (EVar "root")) (EVar "dir")) (EVar "False"))) (EApp (EVar "failed") (EVar "e")) (EVar "Strayed")))))) (arm (PCon "Linked") () (EVar "Strayed")) (arm (PCon "Held") () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "root") (EVar "dir")) (EApp (EVar "not") (EApp (EApp (EVar "leadsTo") (EVar "root")) (EVar "dir")))) (EVar "Strayed") (EApp (EApp (EApp (EApp (EVar "beneathPattern") (EVar "dir")) (EVar "stem")) (EVar "names")) (EFieldAccess (EVar "call") "onEntry")))))))))
(DTypeSig false "ownEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "ownEntry" ((PVar "root") (PVar "dir") (PVar "strict")) (EIf (EBinOp "==" (EVar "root") (EVar "dir")) (EApp (EVar "namedPlace") (EVar "dir")) (EMatch (EApp (EVar "namedPlace") (EVar "dir")) (arm (PCon "Failed" (PVar "token") (PVar "said")) () (EIf (EApp (EApp (EApp (EVar "namesNow") (EVar "root")) (EVar "dir")) (EVar "strict")) (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")) (EVar "Strayed"))) (arm (PCon "At" (PVar "place")) () (EIf (EApp (EApp (EVar "sameEntry") (EVar "root")) (EVar "dir")) (EApp (EVar "At") (EVar "place")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "strict")) (EApp (EVar "absentAt") (EVar "place"))) (EApp (EApp (EApp (EVar "namesNow") (EVar "root")) (EVar "dir")) (EVar "False"))) (EVar "Dangling") (EVar "Strayed")))) (arm (PVar "other") () (EVar "other")))))
(DTypeSig false "absentAt" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))
(DFunDef false "absentAt" ((PVar "place")) (EMatch (EApp (EVar "kindOf") (EVar "place")) (arm (PCon "Absent") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "beneathPattern" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))
(DFunDef false "beneathPattern" ((PVar "dir") (PVar "stem") (PVar "names") (PVar "entry")) (EIf (EBinOp "==" (EVar "stem") (ELit (LString ""))) (EApp (EApp (EApp (EVar "walk") (EVar "dir")) (EVar "names")) (EVar "entry")) (EMatch (EVar "names") (arm (PList) () (EVar "Outside")) (arm (PList (PVar "only")) () (EMatch (EApp (EApp (EApp (EVar "walk") (EVar "dir")) (EListLit (EVar "only"))) (EVar "True")) (arm (PCon "At" (PVar "here")) () (EIf (EVar "entry") (EApp (EVar "At") (EVar "here")) (EMatch (EApp (EVar "kindOf") (EVar "here")) (arm (PCon "Link" PWild) () (EVar "Strayed")) (arm (PCon "Unknown" (PVar "e")) () (EApp (EVar "failed") (EVar "e"))) (arm PWild () (EApp (EVar "At") (EVar "here")))))) (arm (PVar "said") () (EVar "said")))) (arm (PCons (PVar "first") (PVar "more")) () (EIf (EBinOp ">" (EApp (EVar "stringByteLength") (EVar "first")) (EVar "nameMax")) (EVar "tooLong") (EMatch (EApp (EVar "kindOf") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "first"))) (arm (PCon "Link" PWild) () (EVar "Strayed")) (arm (PCon "Directory") () (EApp (EApp (EApp (EVar "walk") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "first"))) (EVar "more")) (EVar "entry"))) (arm (PCon "Absent") () (EApp (EApp (EVar "Failed") (ELit (LString "ENOENT"))) (ELit (LString "No such file or directory")))) (arm (PCon "Other") () (EApp (EApp (EVar "Failed") (ELit (LString "ENOTDIR"))) (ELit (LString "Not a directory")))) (arm (PCon "Unknown" (PVar "e")) () (EApp (EVar "failed") (EVar "e")))))))))
(DTypeSig false "elementPlace" (TyFun (TyCon "Held") (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "elementPlace" ((PVar "element") (PVar "text") (PVar "call")) (EMatch (EApp (EApp (EApp (EVar "elementSaid") (EVar "element")) (EVar "text")) (EVar "call")) (arm (PCon "Strayed") ((GBool (EApp (EVar "linkless") (EVar "element")))) (EVar "Outside")) (arm (PVar "said") () (EVar "said"))))
(DTypeSig false "linkless" (TyFun (TyCon "Held") (TyCon "Bool")))
(DFunDef false "linkless" ((PCon "HeldExact" (PCon "Some" (PVar "written")) (PCon "Some" (PVar "followed")) PWild PWild)) (EBinOp "==" (EVar "written") (EVar "followed")))
(DFunDef false "linkless" ((PCon "HeldPattern" (PCon "Some" (PVar "written")) (PCon "Some" (PVar "dir")) PWild PWild)) (EBinOp "==" (EVar "written") (EVar "dir")))
(DFunDef false "linkless" (PWild) (EVar "False"))
(DTypeSig false "elementSaid" (TyFun (TyCon "Held") (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "elementSaid" ((PCon "HeldAll") PWild PWild) (EVar "Outside"))
(DFunDef false "elementSaid" ((PCon "HeldExact" (PVar "written") (PVar "followed") (PVar "named") (PVar "pointed")) (PVar "text") (PVar "call")) (EApp (EApp (EApp (EVar "exactPlace") (EApp (EApp (EApp (EApp (EVar "HeldExact") (EVar "written")) (EVar "followed")) (EVar "named")) (EVar "pointed"))) (EVar "text")) (EVar "call")))
(DFunDef false "elementSaid" ((PCon "HeldPattern" (PVar "written") (PVar "dir") (PVar "stem") (PVar "pointed")) (PVar "text") (PVar "call")) (EBlock (DoLet false false (PVar "place") (EIf (EBinOp "||" (EFieldAccess (EVar "call") "writes") (EApp (EVar "isSome") (EVar "dir"))) (EVar "dir") (EVar "pointed"))) (DoLet false false (PVar "byWritten") (EMatch (EVar "written") (arm (PCon "Some" (PVar "root")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patternPlaceFrom") (EVar "written")) (EVar "root")) (EVar "place")) (EVar "stem")) (EVar "text")) (EVar "call"))) (arm (PCon "None") () (EVar "Outside")))) (DoLet false false (PVar "byDir") (EMatch (EVar "dir") (arm (PCon "Some" (PVar "root")) ((GBool (EBinOp "&&" (EApp (EVar "refusing") (EVar "byWritten")) (EBinOp "/=" (EVar "written") (EVar "dir"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patternPlaceFrom") (EVar "written")) (EVar "root")) (EVar "dir")) (EVar "stem")) (EVar "text")) (EVar "call"))) (arm PWild () (EVar "Outside")))) (DoExpr (EMatch (EVar "byDir") (arm (PCon "Outside") () (EVar "byWritten")) (arm (PVar "said") () (EVar "said"))))))
(DTypeSig false "refusing" (TyFun (TyCon "Said") (TyCon "Bool")))
(DFunDef false "refusing" ((PCon "Outside")) (EVar "True"))
(DFunDef false "refusing" ((PCon "Strayed")) (EVar "True"))
(DFunDef false "refusing" (PWild) (EVar "False"))
(DTypeSig false "authoritySaid" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Held")) (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))
(DFunDef false "authoritySaid" ((PVar "vague") (PVar "elements") (PVar "text") (PVar "call")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PList)) (EVar "best")) (clause ((PVar "best") (PCons (PVar "element") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "elementPlace") (EVar "element")) (EVar "text")) (EVar "call")) (arm (PCon "At" PWild) ((GBool (EVar "vague"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "better") (EVar "best")) (EVar "Inexact"))) (EVar "rest"))) (arm (PCon "At" (PVar "place")) () (EApp (EVar "At") (EVar "place"))) (arm (PCon "Canonical") () (EVar "Canonical")) (arm (PVar "said") () (EApp (EApp (EVar "go") (EApp (EApp (EVar "better") (EVar "best")) (EVar "said"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "Outside")) (EVar "elements"))))
(DTypeSig false "better" (TyFun (TyCon "Said") (TyFun (TyCon "Said") (TyCon "Said"))))
(DFunDef false "better" ((PCon "Failed" (PVar "token") (PVar "said")) PWild) (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")))
(DFunDef false "better" (PWild (PCon "Failed" (PVar "token") (PVar "said"))) (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")))
(DFunDef false "better" ((PCon "Outside") (PVar "said")) (EVar "said"))
(DFunDef false "better" ((PCon "Strayed") (PVar "said")) (EIf (EApp (EVar "not") (EApp (EVar "refusing") (EVar "said"))) (EVar "said") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "better" ((PVar "best") PWild) (EVar "best"))
(DTypeSig false "isAll" (TyFun (TyCon "Held") (TyCon "Bool")))
(DFunDef false "isAll" ((PCon "HeldAll")) (EVar "True"))
(DFunDef false "isAll" (PWild) (EVar "False"))
(DTypeSig true "walkStopped" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "walkStopped" ((PVar "token")) (EApp (EApp (EVar "elem") (EVar "token")) (EListLit (ELit (LString "ENOENT")) (ELit (LString "ENOTDIR")) (ELit (LString "ELOOP")) (ELit (LString "EACCES")))))
(DTypeSig false "boundsRefuse" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Held"))) (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))))
(DFunDef false "boundsRefuse" ((PVar "bounds") (PVar "text") (PVar "call")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "elements") (PVar "rest"))) (EBlock (DoLet false false (PVar "refuses") (EIf (EApp (EApp (EVar "anyList") (EVar "isAll")) (EVar "elements")) (EVar "False") (EMatch (EApp (EApp (EApp (EApp (EVar "authoritySaid") (EVar "False")) (EVar "elements")) (EVar "text")) (EVar "call")) (arm (PCon "Outside") () (EVar "True")) (arm (PCon "Strayed") () (EVar "True")) (arm (PCon "Inexact") () (EVar "True")) (arm (PCon "Failed" (PVar "token") PWild) () (EApp (EVar "not") (EApp (EVar "walkStopped") (EVar "token")))) (arm PWild () (EVar "False"))))) (DoExpr (EBinOp "||" (EVar "refuses") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "bounds"))))
(DTypeSig true "heldWithin" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Held"))) (TyFun (TyCon "Held") (TyEffect ("FileRead") (Some "e") (TyCon "Held"))))))
(DFunDef false "heldWithin" (PWild (PList) (PVar "element")) (EVar "element"))
(DFunDef false "heldWithin" (PWild PWild (PCon "HeldAll")) (EVar "HeldAll"))
(DFunDef false "heldWithin" ((PVar "write") (PVar "bounds") (PCon "HeldPattern" (PVar "written") (PVar "dir") (PVar "stem") (PVar "pointed"))) (EBlock (DoLet false false (PVar "call") (ERecordCreate "Call" ((fa "onEntry" (EBinOp "/=" (EVar "stem") (ELit (LString "")))) (fa "writes" (EVar "write"))))) (DoLet false false (PVar "name") (EIf (EBinOp "||" (EBinOp "==" (EVar "stem") (ELit (LString "."))) (EBinOp "==" (EVar "stem") (ELit (LString "..")))) (ELit (LString "x")) (ELit (LString "")))) (DoLet false true (PVar "under") (ELam ((PVar "root")) (EIf (EBinOp "==" (EVar "stem") (ELit (LString ""))) (EVar "root") (EApp (EApp (EVar "appendComponent") (EVar "root")) (EBinOp "++" (EVar "stem") (EVar "name")))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "leaves") (EVar "bounds")) (EVar "written")) (EVar "dir")) (EApp (EApp (EVar "map") (EVar "under")) (EVar "written"))) (EVar "call")) (EApp (EApp (EApp (EApp (EVar "HeldPattern") (EVar "written")) (EVar "None")) (EVar "stem")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "HeldPattern") (EVar "written")) (EVar "dir")) (EVar "stem")) (EVar "pointed"))))))
(DFunDef false "heldWithin" ((PVar "write") (PVar "bounds") (PCon "HeldExact" (PVar "written") (PVar "followed") (PVar "named") (PVar "pointed"))) (EBlock (DoLet false false (PVar "call") (ERecordCreate "Call" ((fa "onEntry" (EVar "False")) (fa "writes" (EVar "write"))))) (DoLet false false (PVar "gone") (EApp (EApp (EApp (EApp (EApp (EVar "leaves") (EVar "bounds")) (EVar "written")) (EVar "followed")) (EVar "written")) (EVar "call"))) (DoLet false false (PVar "entryGone") (EIf (EBinOp "==" (EVar "named") (EVar "followed")) (EVar "gone") (EApp (EApp (EApp (EApp (EApp (EVar "leaves") (EVar "bounds")) (EVar "written")) (EVar "named")) (EVar "written")) (ERecordUpdate (EVar "call") ((fa "onEntry" (EVar "True"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HeldExact") (EVar "written")) (EIf (EVar "gone") (EVar "None") (EVar "followed"))) (EIf (EVar "entryGone") (EVar "None") (EVar "named"))) (EIf (EVar "gone") (EVar "None") (EVar "pointed"))))))
(DTypeSig false "leaves" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Held"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))))))
(DFunDef false "leaves" ((PVar "bounds") (PVar "written") (PVar "form") (PVar "text") (PVar "call")) (EMatch (ETuple (EVar "written") (EVar "text")) (arm (PTuple (PCon "Some" (PVar "own")) PWild) ((GBool (EBinOp "||" (EBinOp "==" (EVar "form") (EVar "written")) (EApp (EVar "textSpecial") (EVar "own"))))) (EVar "False")) (arm (PTuple PWild (PCon "Some" (PVar "path"))) () (EApp (EApp (EApp (EVar "boundsRefuse") (EVar "bounds")) (EVar "path")) (EVar "call"))) (arm PWild () (EVar "True"))))
(DTypeSig false "ownText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "ownText" ((PVar "cwd") (PVar "path") (PVar "text") (PVar "el")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "el") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "el")))) (EBinOp "==" (EApp (EVar "namesDirectory") (EVar "el")) (EApp (EVar "namesDirectory") (EVar "path")))) (EBinOp "==" (EApp (EApp (EVar "writtenText") (EVar "cwd")) (EVar "el")) (EApp (EVar "Some") (EVar "text")))))
(DData Public "Leaf" () ((variant "AsEntry" (ConPos)) (variant "Followed" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Leaf")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AsEntry") (PCon "AsEntry")) () (EVar "True")) (arm (PTuple (PCon "Followed") (PCon "Followed")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "judge" (TyFun (TyCon "String") (TyFun (TyCon "Leaf") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyEffect ("FileRead") (Some "e") (TyCon "Judged")))))))
(DFunDef false "judge" ((PVar "path") (PVar "leaf") (PVar "write") (PVar "authorities")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "toOption") (EApp (EVar "canonicalizePath") (ELit (LString "."))))) (DoLet false false (PVar "first") (EMatch (EVar "authorities") (arm (PCons (PCon "Authority" (PVar "elements") PWild PWild) PWild) () (EVar "elements")) (arm (PList) () (EListLit)))) (DoLet false false (PVar "entry") (EIf (EApp (EVar "namesDirectory") (EVar "path")) (EVar "Followed") (EVar "leaf"))) (DoExpr (EMatch (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "writtenText") (EVar "cwd")) (EVar "path"))) (arm (PCon "None") () (EApp (EApp (EVar "Refused") (EVar "first")) (EVar "Unresolved"))) (arm (PCon "Some" (PVar "text")) () (EIf (EApp (EVar "textSpecial") (EVar "text")) (EVar "ByCanonical") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "askAll") (EVar "cwd")) (EVar "path")) (EVar "text")) (EVar "entry")) (EVar "write")) (EVar "authorities"))))))))
(DTypeSig false "askAll" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Leaf") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyEffect ("FileRead") (Some "e") (TyCon "Judged")))))))))
(DFunDef false "askAll" ((PVar "cwd") (PVar "path") (PVar "text") (PVar "leaf") (PVar "write") (PVar "authorities")) (ELetGroup ((lgb "vague" (clause () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EApp (EVar "any") (EVar "inexact")) (EVar "cwd"))))) (lgb "call" (clause () (ERecordCreate "Call" ((fa "onEntry" (EBinOp "==" (EVar "leaf") (EVar "AsEntry"))) (fa "writes" (EVar "write")))))) (lgb "go" (clause ((PVar "so") (PList)) (EMatch (ETuple (EFieldAccess (EVar "so") "strayed") (EFieldAccess (EVar "so") "fault") (EFieldAccess (EVar "so") "held")) (arm (PTuple (PCon "Some" (PTuple (PVar "elements") (PVar "said"))) PWild PWild) () (EApp (EApp (EVar "Refused") (EVar "elements")) (EVar "said"))) (arm PWild ((GBool (EFieldAccess (EVar "so") "canonical"))) (EVar "ByCanonical")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PVar "token") (PVar "said"))) PWild) () (EApp (EApp (EVar "HostFailed") (EVar "token")) (EVar "said"))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" PWild)) () (EVar "Admitted")) (arm (PTuple (PCon "None") (PCon "None") (PCon "None")) () (EVar "Plain")))) (clause ((PVar "so") (PCons (PCon "Authority" (PVar "elements") (PVar "fixed") (PVar "own")) (PVar "rest"))) (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "isAll")) (EVar "fixed")) (EBinOp "&&" (EVar "own") (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "ownText") (EVar "cwd")) (EVar "path")) (EVar "text"))) (EVar "elements")))) (EApp (EApp (EVar "go") (EVar "so")) (EVar "rest")) (EMatch (EApp (EApp (EApp (EApp (EVar "authoritySaid") (EVar "vague")) (EVar "fixed")) (EVar "text")) (EVar "call")) (arm (PCon "Canonical") () (EApp (EApp (EVar "go") (ERecordUpdate (EVar "so") ((fa "canonical" (EVar "True"))))) (EVar "rest"))) (arm (PCon "Failed" (PVar "token") (PVar "said")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "faulted") (EVar "token")) (EVar "said")) (EVar "so"))) (EVar "rest"))) (arm (PCon "At" (PVar "place")) () (EMatch (EFieldAccess (EVar "so") "held") (arm (PCon "Some" (PVar "other")) ((GBool (EBinOp "/=" (EVar "other") (EVar "place")))) (EApp (EApp (EVar "go") (ERecordUpdate (EVar "so") ((fa "strayed" (EApp (EVar "Some") (ETuple (EVar "elements") (EVar "Strayed"))))))) (EVar "rest"))) (arm PWild () (EApp (EApp (EVar "go") (ERecordUpdate (EVar "so") ((fa "held" (EApp (EVar "Some") (EVar "place")))))) (EVar "rest"))))) (arm (PCon "Dangling") ((GBool (EApp (EVar "not") (EVar "write")))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "faulted") (ELit (LString "ENOENT"))) (ELit (LString "No such file or directory"))) (EVar "so"))) (EVar "rest"))) (arm (PCon "Outside") () (EApp (EApp (EVar "Refused") (EVar "elements")) (EVar "Outside"))) (arm (PVar "said") () (EApp (EApp (EVar "go") (ERecordUpdate (EVar "so") ((fa "strayed" (EApp (EVar "Some") (ETuple (EVar "elements") (EVar "said"))))))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "unasked")) (EVar "authorities"))))
(DData Private "Asked" () ((variant "Asked" (ConNamed (field "held" (TyApp (TyCon "Option") (TyCon "String"))) (field "fault" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))) (field "canonical" (TyCon "Bool")) (field "strayed" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Said"))))))) ())
(DTypeSig false "unasked" (TyCon "Asked"))
(DFunDef false "unasked" () (ERecordCreate "Asked" ((fa "held" (EVar "None")) (fa "fault" (EVar "None")) (fa "canonical" (EVar "False")) (fa "strayed" (EVar "None")))))
(DTypeSig false "faulted" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Asked") (TyCon "Asked")))))
(DFunDef false "faulted" ((PVar "token") (PVar "said") (PVar "so")) (EMatch (EFieldAccess (EVar "so") "fault") (arm (PCon "None") () (ERecordUpdate (EVar "so") ((fa "fault" (EApp (EVar "Some") (ETuple (EVar "token") (EVar "said"))))))) (arm (PCon "Some" PWild) () (EVar "so"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "canonical_path") ((mem "canonPath" false) (mem "pathComponents" false) (mem "appendComponent" false) (mem "pathMax" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinWith" false) (mem "splitOnChar" false) (mem "startsWith" false) (mem "endsWith" false) (mem "anyList" false) (mem "allList" false) (mem "isEmptyL" false) (mem "initList" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "dropWhileEnd" false) (mem "trim" false))))
(DData Public "Held" () ((variant "HeldAll" (ConPos)) (variant "HeldPattern" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))) (variant "HeldExact" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DData Public "Said" () ((variant "At" (ConPos (TyCon "String"))) (variant "Outside" (ConPos)) (variant "Strayed" (ConPos)) (variant "Dangling" (ConPos)) (variant "Unresolved" (ConPos)) (variant "Inexact" (ConPos)) (variant "Canonical" (ConPos)) (variant "Failed" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "Authority" () ((variant "Authority" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Held")) (TyCon "Bool")))) ())
(DData Public "Judged" () ((variant "Admitted" (ConPos)) (variant "Plain" (ConPos)) (variant "ByCanonical" (ConPos)) (variant "Refused" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "Said"))) (variant "HostFailed" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "nameMax" (TyCon "Int"))
(DFunDef false "nameMax" () (ELit (LInt 255)))
(DTypeSig false "walkLinks" (TyCon "Int"))
(DFunDef false "walkLinks" () (ELit (LInt 40)))
(DTypeSig false "walkDepth" (TyCon "Int"))
(DFunDef false "walkDepth" () (ELit (LInt 128)))
(DTypeSig false "fromRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "fromRoot" ((PVar "names")) (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "names"))))
(DTypeSig false "pathText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pathText" ((PVar "cwd") (PVar "p")) (EBlock (DoLet false false (PVar "own") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (EListLit) (EApp (EVar "reverseL") (EApp (EVar "pathComponents") (EVar "cwd"))))) (DoLet false false (PVar "count") (EApp (EVar "listSize") (EVar "own"))) (DoLet false false (PTuple (PVar "stack") PWild PWild) (EApp (EApp (EVar "foldNames") (ETuple (EVar "own") (EDictApp "count") (EDictApp "count"))) (EApp (EVar "pathComponents") (EVar "p")))) (DoLet false false (PVar "text") (EApp (EVar "fromRoot") (EApp (EVar "reverseL") (EVar "stack")))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "stringByteLength") (EVar "text")) (EVar "pathMax")) (EVar "None") (EApp (EVar "Some") (EVar "text"))))))
(DTypeSig false "listSize" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "listSize" ((PVar "xs")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PList)) (EVar "n")) (clause ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "xs"))))
(DTypeSig false "foldNames" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyCon "Int")))))
(DFunDef false "foldNames" ((PVar "state") (PList)) (EVar "state"))
(DFunDef false "foldNames" ((PTuple (PVar "stack") (PVar "len") (PVar "own")) (PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "name") (ELit (LString ".."))) (EBinOp "<=" (EVar "len") (EVar "own"))) (EMatch (EVar "stack") (arm (PList) () (EApp (EApp (EVar "foldNames") (ETuple (EListLit) (ELit (LInt 0)) (ELit (LInt 0)))) (EVar "rest"))) (arm (PCons PWild (PVar "below")) () (EApp (EApp (EVar "foldNames") (ETuple (EVar "below") (EBinOp "-" (EVar "len") (ELit (LInt 1))) (EBinOp "-" (EVar "len") (ELit (LInt 1))))) (EVar "rest")))) (EApp (EApp (EVar "foldNames") (ETuple (EBinOp "::" (EVar "name") (EVar "stack")) (EBinOp "+" (EVar "len") (ELit (LInt 1))) (EVar "own"))) (EVar "rest"))))
(DTypeSig false "textBeneath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textBeneath" ((PVar "text") (PVar "root")) (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (EIf (EBinOp "==" (EVar "text") (EVar "root")) (EApp (EVar "Some") (ELit (LString ""))) (EIf (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "text")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "root")) (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (EVar "None")))))
(DTypeSig false "namesDirectory" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "namesDirectory" ((PVar "p")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "p")) (EBinOp "==" (EVar "p") (ELit (LString ".")))) (EApp (EApp (EVar "endsWith") (ELit (LString "/."))) (EVar "p"))))
(DData Public "Spelt" () ((variant "SpeltName" (ConPos)) (variant "SpeltSlash" (ConPos (TyCon "String"))) (variant "SpeltDots" (ConPos))) ())
(DTypeSig true "endsInName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsInName" ((PVar "p")) (EMatch (EApp (EVar "spelt") (EVar "p")) (arm (PCon "SpeltName") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "spelt" (TyFun (TyCon "String") (TyCon "Spelt")))
(DFunDef false "spelt" ((PVar "p")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "withoutSlashes") (EVar "p"))) (DoExpr (EMatch (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "stem")))) (arm (PLit (LString "")) () (EVar "SpeltDots")) (arm (PLit (LString ".")) () (EVar "SpeltDots")) (arm (PLit (LString "..")) () (EVar "SpeltDots")) (arm PWild () (EIf (EBinOp "==" (EVar "stem") (EVar "p")) (EVar "SpeltName") (EApp (EVar "SpeltSlash") (EVar "stem"))))))))
(DTypeSig false "withoutSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutSlashes" ((PVar "p")) (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "/"))))) (EVar "p")))
(DTypeSig false "textSpecial" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "textSpecial" ((PVar "t")) (EApp (EApp (EVar "anyList") (ELam ((PVar "dir")) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "dir")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "t"))))) (EListLit (ELit (LString "/proc")) (ELit (LString "/dev/fd")) (ELit (LString "/dev/stdin")) (ELit (LString "/dev/stdout")) (ELit (LString "/dev/stderr")))))
(DTypeSig false "inexact" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inexact" ((PVar "text")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "�"))) (EVar "text"))))
(DTypeSig false "readInexact" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "readInexact" ((PVar "written") (PVar "canon")) (EBinOp "&&" (EApp (EVar "inexact") (EVar "canon")) (EBinOp "/=" (EVar "written") (EApp (EVar "Some") (EVar "canon")))))
(DTypeSig true "heldElement" (TyFun (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Held"))))))
(DFunDef false "heldElement" ((PVar "canon") (PVar "cwd") (PVar "el")) (EIf (EBinOp ">=" (EApp (EVar "stringByteLength") (EVar "el")) (EVar "pathMax")) (EApp (EApp (EApp (EApp (EVar "HeldExact") (EVar "None")) (EVar "None")) (EVar "None")) (EVar "None")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "el")) (EBlock (DoLet false false (PVar "concrete") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "el")) (ELit (LInt 1)))) (EVar "el"))) (DoExpr (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "concrete"))) (arm (PList (PLit (LString ""))) () (EVar "HeldAll")) (arm (PList) () (EVar "HeldAll")) (arm (PCons (PVar "stem") (PVar "revDir")) () (EBlock (DoLet false false (PVar "dirText") (EMatch (EVar "revDir") (arm (PList) () (ELit (LString "."))) (arm PWild () (EBlock (DoLet false false (PVar "joined") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EApp (EVar "reverseL") (EVar "revDir")))) (DoExpr (EIf (EBinOp "==" (EVar "joined") (ELit (LString ""))) (ELit (LString "/")) (EVar "joined"))))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "stringByteLength") (EVar "stem")) (EVar "nameMax")) (EApp (EApp (EApp (EApp (EVar "HeldPattern") (EVar "None")) (EVar "None")) (EVar "stem")) (EVar "None")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "canon") (EVar "False")) (EVar "dirText"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HeldPattern") (EApp (EApp (EVar "writtenText") (EVar "cwd")) (EVar "dirText"))) (EVar "dir")) (EVar "stem")) (EApp (EApp (EApp (EVar "pointedFrom") (EVar "canon")) (EVar "dir")) (EVar "dirText")))))))))))) (EIf (EBinOp "==" (EVar "el") (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "HeldExact") (EVar "None")) (EVar "None")) (EVar "None")) (EVar "None")) (EBlock (DoLet false false (PVar "followed") (EApp (EApp (EVar "canon") (EVar "False")) (EVar "el"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HeldExact") (EApp (EApp (EVar "writtenText") (EVar "cwd")) (EVar "el"))) (EVar "followed")) (EApp (EApp (EVar "canon") (EVar "True")) (EVar "el"))) (EApp (EApp (EApp (EVar "pointedFrom") (EVar "canon")) (EVar "followed")) (EVar "el")))))))))
(DTypeSig false "pointedFrom" (TyFun (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "pointedFrom" (PWild (PCon "Some" PWild) PWild) (EVar "None"))
(DFunDef false "pointedFrom" ((PVar "canon") (PCon "None") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "linkEnd") (EVar "path"))) (ELam ((PVar "at")) (EApp (EApp (EVar "canon") (EVar "False")) (EVar "at")))))
(DTypeSig true "writtenText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "writtenText" ((PVar "cwd") (PVar "text")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "text")) (EApp (EApp (EVar "pathText") (ELit (LString "/"))) (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EVar "cwd")) (ELam ((PVar "dir")) (EApp (EApp (EVar "pathText") (EVar "dir")) (EVar "text"))))))
(DTypeSig false "hostError" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "hostError" ((PVar "e")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar ":"))) (EVar "e")) (arm (PCons (PVar "token") (PCons (PVar "said") (PVar "rest"))) () (ETuple (EVar "token") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "said")) (EApp (EVar "last") (EBinOp "::" (EVar "said") (EVar "rest"))))))) (arm PWild () (ETuple (ELit (LString "EIO")) (EVar "e")))))
(DTypeSig false "failed" (TyFun (TyCon "String") (TyCon "Said")))
(DFunDef false "failed" ((PVar "e")) (EBlock (DoLet false false (PTuple (PVar "token") (PVar "said")) (EApp (EVar "hostError") (EVar "e"))) (DoExpr (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")))))
(DData Private "Kind" () ((variant "Absent" (ConPos)) (variant "Link" (ConPos (TyCon "String"))) (variant "Directory" (ConPos)) (variant "Other" (ConPos)) (variant "Unknown" (ConPos (TyCon "String")))) ())
(DTypeSig false "kindOf" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Kind"))))
(DFunDef false "kindOf" ((PVar "p")) (EMatch (EApp (EVar "readLink") (EVar "p")) (arm (PCon "Ok" (PVar "target")) () (EApp (EVar "Link") (EVar "target"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "token") PWild) (EApp (EVar "hostError") (EVar "e"))) (DoExpr (EIf (EBinOp "==" (EVar "token") (ELit (LString "ENOENT"))) (EVar "Absent") (EIf (EBinOp "/=" (EVar "token") (ELit (LString "EINVAL"))) (EApp (EVar "Unknown") (EVar "e")) (EMatch (EApp (EVar "statFile") (EVar "p")) (arm (PCon "Ok" (PTuple PWild (PCon "True") PWild PWild)) () (EVar "Directory")) (arm (PCon "Ok" PWild) () (EVar "Other")) (arm (PCon "Err" (PVar "e2")) () (EApp (EVar "Unknown") (EVar "e2")))))))))))
(DTypeSig false "linkEnd" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "linkEnd" ((PVar "path")) (ELetGroup ((lgb "go" (clause ((PVar "links") (PVar "at")) (EIf (EBinOp "||" (EBinOp "==" (EVar "at") (ELit (LString ""))) (EBinOp ">=" (EApp (EVar "stringByteLength") (EVar "at")) (EVar "pathMax"))) (EVar "None") (EMatch (EApp (EApp (EVar "firstLost") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "at")) (ELit (LString "/")) (ELit (LString ".")))) (EApp (EVar "pathComponents") (EVar "at"))) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PVar "before") (PVar "name") (PVar "rest"))) () (EMatch (EApp (EVar "kindOf") (EApp (EApp (EVar "appendComponent") (EVar "before")) (EVar "name"))) (arm (PCon "Absent") () (EIf (EBinOp ">" (EVar "links") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "at")) (EVar "None"))) (arm (PCon "Link" (PVar "target")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "target") (ELit (LString ""))) (EBinOp "<" (EVar "links") (EVar "walkLinks"))) (EApp (EVar "not") (EApp (EVar "inexact") (EVar "target")))))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "links") (ELit (LInt 1)))) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EBinOp "::" (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "target")) (EVar "target") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EVar "rest"))))) (arm (PCon "Link" PWild) () (EVar "None")) (arm (PCon "Directory") () (EVar "None")) (arm (PCon "Other") () (EVar "None")) (arm (PCon "Unknown" PWild) () (EVar "None"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "path"))))
(DTypeSig false "firstLost" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "firstLost" (PWild (PList)) (EVar "None"))
(DFunDef false "firstLost" ((PVar "before") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "appendComponent") (EVar "before")) (EVar "name"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "here")) (EApp (EApp (EVar "firstLost") (EVar "here")) (EVar "rest")) (EApp (EVar "Some") (ETuple (EVar "before") (EVar "name") (EVar "rest")))))))
(DData Private "Plain" () ((variant "Held" (ConPos)) (variant "Linked" (ConPos)) (variant "Missing" (ConPos (TyCon "String")))) ())
(DTypeSig false "plainDir" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Plain"))))
(DFunDef false "plainDir" ((PVar "dir")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "Held")) (clause ((PVar "at") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "appendComponent") (EVar "at")) (EVar "name"))) (DoExpr (EIf (EBinOp "==" (EVar "name") (ELit (LString ".."))) (EApp (EVar "Missing") (EBinOp "++" (EBinOp "++" (ELit (LString "EINVAL: ")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ": Invalid argument")))) (EMatch (EApp (EVar "kindOf") (EVar "here")) (arm (PCon "Directory") () (EApp (EApp (EVar "go") (EVar "here")) (EVar "rest"))) (arm (PCon "Link" PWild) () (EVar "Linked")) (arm (PCon "Absent") () (EApp (EVar "Missing") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ": No such file or directory"))))) (arm (PCon "Other") () (EApp (EVar "Missing") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ": Not a directory"))))) (arm (PCon "Unknown" (PVar "e")) () (EApp (EVar "Missing") (EVar "e")))))))))) (EApp (EApp (EVar "go") (ELit (LString "/"))) (EApp (EVar "pathComponents") (EVar "dir")))))
(DTypeSig false "leadsTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "leadsTo" ((PVar "written") (PVar "place")) (EMatch (EApp (EVar "canonicalizePath") (EVar "written")) (arm (PCon "Ok" (PVar "real")) () (EBinOp "==" (EVar "real") (EVar "place"))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "tooLong" (TyCon "Said"))
(DFunDef false "tooLong" () (EApp (EApp (EVar "Failed") (ELit (LString "ENAMETOOLONG"))) (ELit (LString "File name too long"))))
(DTypeSig false "afterTarget" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "afterTarget" ((PList)) (EListLit (ELit (LString ""))))
(DFunDef false "afterTarget" ((PVar "rest")) (EVar "rest"))
(DTypeSig false "textBytes" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))
(DFunDef false "textBytes" ((PList)) (ELit (LInt 0)))
(DFunDef false "textBytes" ((PCons (PVar "part") (PVar "rest"))) (ELetGroup ((lgb "go" (clause ((PVar "n") (PList)) (EVar "n")) (clause ((PVar "n") (PCons (PVar "p") (PVar "more"))) (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EApp (EVar "stringByteLength") (EVar "p")))) (EVar "more"))))) (EApp (EApp (EVar "go") (EApp (EVar "stringByteLength") (EVar "part"))) (EVar "rest"))))
(DTypeSig false "walk" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "walk" ((PVar "root") (PVar "names") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PVar "stack") PWild (PList) PWild PWild PWild) (EApp (EVar "At") (EApp (EApp (EVar "placeText") (EVar "root")) (EVar "stack")))) (clause ((PVar "stack") (PVar "depth") (PCons (PLit (LString "")) (PVar "rest")) (PVar "asDir") (PVar "links") (PVar "fromLink")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "stack")) (EVar "depth")) (EVar "rest")) (EVar "asDir")) (EVar "links")) (EVar "fromLink"))) (clause ((PVar "stack") (PVar "depth") (PCons (PVar "name") (PVar "rest")) (PVar "asDir") (PVar "links") (PVar "fromLink")) (EBlock (DoLet false false (PVar "isLast") (EApp (EApp (EVar "allList") (ELam ((PVar "part")) (EBinOp "||" (EBinOp "==" (EVar "part") (ELit (LString ""))) (EBinOp "==" (EVar "part") (ELit (LString ".")))))) (EVar "rest"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "placeText") (EVar "root")) (EBinOp "::" (EVar "name") (EVar "stack")))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "stringByteLength") (EVar "name")) (EVar "nameMax")) (EVar "tooLong") (EIf (EBinOp "==" (EVar "name") (ELit (LString "."))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "stack")) (EVar "depth")) (EVar "rest")) (EVar "asDir")) (EVar "links")) (EVar "fromLink")) (EIf (EBinOp "==" (EVar "name") (ELit (LString ".."))) (EMatch (EVar "stack") (arm (PList) () (EVar "Strayed")) (arm (PCons PWild (PVar "below")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "below")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EVar "asDir")) (EVar "links")) (EVar "fromLink")))) (EIf (EBinOp "&&" (EBinOp "&&" (EVar "isLast") (EVar "entry")) (EApp (EVar "not") (EVar "asDir"))) (EApp (EVar "At") (EVar "here")) (EMatch (EApp (EVar "kindOf") (EVar "here")) (arm (PCon "Absent") () (EIf (EApp (EVar "not") (EVar "isLast")) (EApp (EApp (EVar "Failed") (ELit (LString "ENOENT"))) (ELit (LString "No such file or directory"))) (EIf (EVar "fromLink") (EVar "Dangling") (EApp (EVar "At") (EVar "here"))))) (arm (PCon "Link" (PVar "target")) () (EIf (EApp (EVar "inexact") (EVar "target")) (EVar "Inexact") (EIf (EBinOp ">=" (EVar "links") (EVar "walkLinks")) (EApp (EApp (EVar "Failed") (ELit (LString "ELOOP"))) (ELit (LString "Too many levels of symbolic links"))) (EIf (EBinOp "==" (EVar "target") (ELit (LString ""))) (EApp (EApp (EVar "Failed") (ELit (LString "ENOENT"))) (ELit (LString "No such file or directory"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "target")) (EVar "Strayed") (EIf (EBinOp ">" (EBinOp "+" (EBinOp "+" (EApp (EVar "stringByteLength") (EVar "target")) (ELit (LInt 1))) (EApp (EVar "textBytes") (EVar "rest"))) (EVar "pathMax")) (EVar "tooLong") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "stack")) (EVar "depth")) (EBinOp "++" (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "target")) (EApp (EVar "afterTarget") (EVar "rest")))) (EBinOp "||" (EVar "asDir") (EBinOp "&&" (EVar "isLast") (EApp (EVar "namesDirectory") (EVar "target"))))) (EBinOp "+" (EVar "links") (ELit (LInt 1)))) (EBinOp "||" (EVar "fromLink") (EVar "isLast"))))))))) (arm (PCon "Directory") () (EIf (EVar "isLast") (EApp (EVar "At") (EVar "here")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "depth") (ELit (LInt 1))) (EVar "walkDepth")) (EVar "tooLong") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "name") (EVar "stack"))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EVar "asDir")) (EVar "links")) (EVar "fromLink"))))) (arm (PCon "Other") () (EIf (EVar "isLast") (EApp (EVar "At") (EVar "here")) (EApp (EApp (EVar "Failed") (ELit (LString "ENOTDIR"))) (ELit (LString "Not a directory"))))) (arm (PCon "Unknown" (PVar "e")) () (EApp (EVar "failed") (EVar "e"))))))))))))) (EIf (EBinOp ">=" (EApp (EVar "textBytes") (EVar "names")) (EVar "pathMax")) (EVar "tooLong") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EListLit)) (ELit (LInt 0))) (EVar "names")) (EVar "False")) (ELit (LInt 0))) (EVar "False")))))
(DTypeSig false "placeText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "placeText" ((PVar "root") (PVar "stack")) (ELetGroup ((lgb "go" (clause ((PVar "dir") (PList)) (EVar "dir")) (clause ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "name"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "root")) (EApp (EVar "reverseL") (EVar "stack")))))
(DTypeSig false "dirName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirName" ((PVar "text")) (EMatch (EApp (EVar "initList") (EApp (EVar "pathComponents") (EVar "text"))) (arm (PList) () (ELit (LString "/"))) (arm (PVar "names") () (EApp (EVar "fromRoot") (EVar "names")))))
(DTypeSig false "baseName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "baseName" ((PVar "text")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EApp (EVar "pathComponents") (EVar "text")))))
(DTypeSig false "namedPlace" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))
(DFunDef false "namedPlace" ((PVar "canon")) (EMatch (EApp (EVar "plainDir") (EApp (EVar "dirName") (EVar "canon"))) (arm (PCon "Held") () (EApp (EVar "At") (EVar "canon"))) (arm (PCon "Linked") () (EVar "Strayed")) (arm (PCon "Missing" (PVar "e")) () (EApp (EVar "failed") (EVar "e")))))
(DData Private "Call" () ((variant "Call" (ConNamed (field "onEntry" (TyCon "Bool")) (field "writes" (TyCon "Bool"))))) ())
(DTypeSig false "exactPlace" (TyFun (TyCon "Held") (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "exactPlace" ((PCon "HeldExact" (PVar "written") (PVar "followed") (PVar "named") (PVar "pointed")) (PVar "text") (PVar "call")) (EBlock (DoLet false false (PVar "entry") (EFieldAccess (EVar "call") "onEntry")) (DoLet false false (PVar "byEntry") (EBinOp "||" (EBinOp "==" (EVar "written") (EApp (EVar "Some") (EVar "text"))) (EBinOp "==" (EVar "named") (EApp (EVar "Some") (EVar "text"))))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "||" (EVar "byEntry") (EBinOp "==" (EVar "followed") (EApp (EVar "Some") (EVar "text"))))) (EVar "Outside") (EMatch (EIf (EBinOp "&&" (EVar "entry") (EVar "byEntry")) (EVar "named") (EVar "followed")) (arm (PCon "Some" (PVar "canon")) () (EApp (EApp (EApp (EApp (EVar "exactCanon") (EVar "written")) (EVar "canon")) (EVar "text")) (EVar "entry"))) (arm (PCon "None") () (EMatch (EVar "pointed") (arm (PCon "None") () (EVar "Strayed")) (arm (PCon "Some" (PVar "canon")) ((GBool (EApp (EVar "not") (EFieldAccess (EVar "call") "writes")))) (EApp (EApp (EApp (EApp (EVar "exactCanon") (EVar "written")) (EVar "canon")) (EVar "text")) (EVar "entry"))) (arm (PCon "Some" (PVar "canon")) () (EIf (EApp (EApp (EApp (EVar "namesNow") (EVar "text")) (EVar "canon")) (EVar "entry")) (EVar "Dangling") (EVar "Strayed"))))))))))
(DFunDef false "exactPlace" (PWild PWild PWild) (EVar "Outside"))
(DTypeSig false "exactCanon" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))
(DFunDef false "exactCanon" ((PVar "written") (PVar "canon") (PVar "text") (PVar "entry")) (EIf (EApp (EVar "textSpecial") (EVar "canon")) (EIf (EApp (EApp (EApp (EVar "namesSpecial") (EVar "text")) (EVar "canon")) (EVar "entry")) (EVar "Canonical") (EVar "Strayed")) (EIf (EApp (EApp (EVar "readInexact") (EVar "written")) (EVar "canon")) (EVar "Inexact") (EMatch (EApp (EVar "namedPlace") (EVar "canon")) (arm (PCon "At" (PVar "place")) () (EApp (EApp (EApp (EVar "exactAt") (EVar "place")) (EVar "text")) (EVar "entry"))) (arm (PCon "Failed" (PVar "token") (PVar "said")) () (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (EVar "canon")) (EApp (EApp (EApp (EVar "namesNow") (EVar "text")) (EVar "canon")) (EVar "entry"))) (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")) (EVar "Strayed"))) (arm (PVar "other") () (EVar "other"))))))
(DTypeSig false "namesNow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))))
(DFunDef false "namesNow" ((PVar "text") (PVar "canon") (PVar "entry")) (EIf (EVar "entry") (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseName") (EVar "text")) (EApp (EVar "baseName") (EVar "canon"))) (EApp (EApp (EVar "leadsNow") (EApp (EVar "dirName") (EVar "text"))) (EApp (EVar "dirName") (EVar "canon")))) (EApp (EApp (EVar "leadsNow") (EVar "text")) (EVar "canon"))))
(DTypeSig false "namesSpecial" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))))
(DFunDef false "namesSpecial" ((PVar "text") (PVar "canon") (PVar "entry")) (EIf (EVar "entry") (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseName") (EVar "text")) (EApp (EVar "baseName") (EVar "canon"))) (EApp (EApp (EApp (EVar "namesSpecial") (EApp (EVar "dirName") (EVar "text"))) (EApp (EVar "dirName") (EVar "canon"))) (EVar "False"))) (EBlock (DoLet false false (PVar "form") (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "text"))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "form") (EApp (EVar "Some") (EVar "canon"))) (EBinOp "==" (EApp (EApp (EApp (EVar "pointedFrom") (EVar "canonPath")) (EVar "form")) (EVar "text")) (EApp (EVar "Some") (EVar "canon"))))))))
(DTypeSig false "leadsNow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "leadsNow" ((PVar "text") (PVar "canon")) (EApp (EApp (EVar "hasForm") (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EVar "linkEnd") (EVar "text")))) (EVar "canon")))
(DTypeSig false "hasForm" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "hasForm" ((PVar "at") (PVar "canon")) (EBinOp "||" (EApp (EApp (EVar "leadsTo") (EVar "at")) (EVar "canon")) (EApp (EApp (EVar "namesAbsent") (EVar "at")) (EVar "canon"))))
(DTypeSig false "namesAbsent" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "namesAbsent" ((PVar "at") (PVar "canon")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "name") (PVar "before")) (PCons (PVar "other") (PVar "canonBefore"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "name") (EVar "other")) (EBinOp "==" (EVar "name") (ELit (LString "..")))) (EVar "False") (EMatch (EApp (EVar "canonicalizePath") (EApp (EVar "fromRoot") (EApp (EVar "reverseL") (EVar "before")))) (arm (PCon "Ok" (PVar "dir")) () (EBinOp "&&" (EBinOp "==" (EVar "dir") (EApp (EVar "fromRoot") (EApp (EVar "reverseL") (EVar "canonBefore")))) (EApp (EApp (EVar "absentIn") (EVar "dir")) (EVar "name")))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "go") (EVar "before")) (EVar "canonBefore")))))) (clause (PWild PWild) (EVar "False")))) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EApp (EVar "pathComponents") (EVar "at")))) (EApp (EVar "reverseL") (EApp (EVar "pathComponents") (EVar "canon"))))))
(DTypeSig false "absentIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "absentIn" ((PVar "dir") (PVar "name")) (EMatch (EApp (EVar "kindOf") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "name"))) (arm (PCon "Absent") () (EVar "True")) (arm (PCon "Unknown" PWild) () (EVar "True")) (arm (PCon "Link" PWild) () (EVar "False")) (arm (PCon "Directory") () (EVar "False")) (arm (PCon "Other") () (EVar "False"))))
(DTypeSig false "sameEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "sameEntry" ((PVar "text") (PVar "place")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseName") (EVar "text")) (EApp (EVar "baseName") (EVar "place"))) (EApp (EApp (EVar "leadsTo") (EApp (EVar "dirName") (EVar "text"))) (EApp (EVar "dirName") (EVar "place")))))
(DTypeSig false "exactAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "exactAt" ((PVar "place") (PVar "text") (PVar "entry")) (EBlock (DoLet false false (PVar "byOwnText") (EBinOp "==" (EVar "text") (EVar "place"))) (DoExpr (EIf (EVar "entry") (EIf (EBinOp "||" (EVar "byOwnText") (EApp (EApp (EVar "sameEntry") (EVar "text")) (EVar "place"))) (EApp (EVar "At") (EVar "place")) (EVar "Strayed")) (EMatch (EApp (EVar "kindOf") (EVar "place")) (arm (PCon "Link" PWild) () (EVar "Strayed")) (arm (PCon "Absent") () (EIf (EBinOp "||" (EVar "byOwnText") (EApp (EApp (EVar "sameEntry") (EVar "text")) (EVar "place"))) (EApp (EVar "At") (EVar "place")) (EIf (EApp (EApp (EApp (EVar "namesNow") (EVar "text")) (EVar "place")) (EVar "False")) (EVar "Dangling") (EVar "Strayed")))) (arm (PCon "Unknown" (PVar "e")) () (EIf (EBinOp "||" (EVar "byOwnText") (EApp (EApp (EApp (EVar "namesNow") (EVar "text")) (EVar "place")) (EVar "False"))) (EApp (EVar "failed") (EVar "e")) (EVar "Strayed"))) (arm PWild () (EIf (EBinOp "||" (EVar "byOwnText") (EApp (EApp (EVar "leadsTo") (EVar "text")) (EVar "place"))) (EApp (EVar "At") (EVar "place")) (EVar "Strayed"))))))))
(DTypeSig false "climbs" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "climbs" ((PVar "floor") (PVar "names")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "depth") (PCons (PVar "name") (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (ELit (LString ".."))) (EBinOp "||" (EBinOp "<" (EBinOp "-" (EVar "depth") (ELit (LInt 1))) (EVar "floor")) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "names"))))
(DTypeSig false "patternPlaceFrom" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))))
(DFunDef false "patternPlaceFrom" ((PVar "written") (PVar "root") (PVar "place") (PVar "stem") (PVar "text") (PVar "call")) (EMatch (EApp (EApp (EVar "textBeneath") (EVar "text")) (EVar "root")) (arm (PCon "None") () (EVar "Outside")) (arm (PCon "Some" (PVar "rest")) () (EBlock (DoLet false false (PVar "names") (EApp (EVar "pathComponents") (EVar "rest"))) (DoLet false false (PVar "admitted") (EIf (EBinOp "==" (EVar "rest") (ELit (LString ""))) (EBinOp "==" (EVar "stem") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (EVar "stem")) (EVar "rest")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EVar "admitted")) (EApp (EApp (EVar "climbs") (EIf (EBinOp "==" (EVar "stem") (ELit (LString ""))) (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "names"))) (EVar "Outside") (EMatch (EVar "place") (arm (PCon "None") () (EVar "Strayed")) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patternIn") (EVar "written")) (EVar "root")) (EVar "dir")) (EVar "stem")) (EVar "names")) (EVar "call"))))))))))
(DTypeSig false "patternIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))))
(DFunDef false "patternIn" ((PVar "written") (PVar "root") (PVar "dir") (PVar "stem") (PVar "names") (PVar "call")) (EIf (EApp (EVar "textSpecial") (EVar "dir")) (EIf (EApp (EApp (EApp (EVar "namesSpecial") (EVar "root")) (EVar "dir")) (EVar "False")) (EVar "Canonical") (EVar "Strayed")) (EIf (EApp (EApp (EVar "readInexact") (EVar "written")) (EVar "dir")) (EVar "Inexact") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "names")) (EFieldAccess (EVar "call") "onEntry")) (EApp (EApp (EApp (EVar "ownEntry") (EVar "root")) (EVar "dir")) (EVar "True")) (EMatch (EApp (EVar "plainDir") (EVar "dir")) (arm (PCon "Missing" (PVar "e")) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "fst") (EApp (EVar "hostError") (EVar "e")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "names")) (EBinOp "||" (EBinOp "==" (EVar "token") (ELit (LString "ENOENT"))) (EBinOp "==" (EVar "token") (ELit (LString "ENOTDIR"))))) (EApp (EApp (EApp (EVar "ownEntry") (EVar "root")) (EVar "dir")) (EFieldAccess (EVar "call") "writes")) (EIf (EBinOp "||" (EBinOp "==" (EVar "root") (EVar "dir")) (EApp (EApp (EApp (EVar "namesNow") (EVar "root")) (EVar "dir")) (EVar "False"))) (EApp (EVar "failed") (EVar "e")) (EVar "Strayed")))))) (arm (PCon "Linked") () (EVar "Strayed")) (arm (PCon "Held") () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "root") (EVar "dir")) (EApp (EVar "not") (EApp (EApp (EVar "leadsTo") (EVar "root")) (EVar "dir")))) (EVar "Strayed") (EApp (EApp (EApp (EApp (EVar "beneathPattern") (EVar "dir")) (EVar "stem")) (EVar "names")) (EFieldAccess (EVar "call") "onEntry")))))))))
(DTypeSig false "ownEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "ownEntry" ((PVar "root") (PVar "dir") (PVar "strict")) (EIf (EBinOp "==" (EVar "root") (EVar "dir")) (EApp (EVar "namedPlace") (EVar "dir")) (EMatch (EApp (EVar "namedPlace") (EVar "dir")) (arm (PCon "Failed" (PVar "token") (PVar "said")) () (EIf (EApp (EApp (EApp (EVar "namesNow") (EVar "root")) (EVar "dir")) (EVar "strict")) (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")) (EVar "Strayed"))) (arm (PCon "At" (PVar "place")) () (EIf (EApp (EApp (EVar "sameEntry") (EVar "root")) (EVar "dir")) (EApp (EVar "At") (EVar "place")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "strict")) (EApp (EVar "absentAt") (EVar "place"))) (EApp (EApp (EApp (EVar "namesNow") (EVar "root")) (EVar "dir")) (EVar "False"))) (EVar "Dangling") (EVar "Strayed")))) (arm (PVar "other") () (EVar "other")))))
(DTypeSig false "absentAt" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))
(DFunDef false "absentAt" ((PVar "place")) (EMatch (EApp (EVar "kindOf") (EVar "place")) (arm (PCon "Absent") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "beneathPattern" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))
(DFunDef false "beneathPattern" ((PVar "dir") (PVar "stem") (PVar "names") (PVar "entry")) (EIf (EBinOp "==" (EVar "stem") (ELit (LString ""))) (EApp (EApp (EApp (EVar "walk") (EVar "dir")) (EVar "names")) (EVar "entry")) (EMatch (EVar "names") (arm (PList) () (EVar "Outside")) (arm (PList (PVar "only")) () (EMatch (EApp (EApp (EApp (EVar "walk") (EVar "dir")) (EListLit (EVar "only"))) (EVar "True")) (arm (PCon "At" (PVar "here")) () (EIf (EVar "entry") (EApp (EVar "At") (EVar "here")) (EMatch (EApp (EVar "kindOf") (EVar "here")) (arm (PCon "Link" PWild) () (EVar "Strayed")) (arm (PCon "Unknown" (PVar "e")) () (EApp (EVar "failed") (EVar "e"))) (arm PWild () (EApp (EVar "At") (EVar "here")))))) (arm (PVar "said") () (EVar "said")))) (arm (PCons (PVar "first") (PVar "more")) () (EIf (EBinOp ">" (EApp (EVar "stringByteLength") (EVar "first")) (EVar "nameMax")) (EVar "tooLong") (EMatch (EApp (EVar "kindOf") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "first"))) (arm (PCon "Link" PWild) () (EVar "Strayed")) (arm (PCon "Directory") () (EApp (EApp (EApp (EVar "walk") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "first"))) (EVar "more")) (EVar "entry"))) (arm (PCon "Absent") () (EApp (EApp (EVar "Failed") (ELit (LString "ENOENT"))) (ELit (LString "No such file or directory")))) (arm (PCon "Other") () (EApp (EApp (EVar "Failed") (ELit (LString "ENOTDIR"))) (ELit (LString "Not a directory")))) (arm (PCon "Unknown" (PVar "e")) () (EApp (EVar "failed") (EVar "e")))))))))
(DTypeSig false "elementPlace" (TyFun (TyCon "Held") (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "elementPlace" ((PVar "element") (PVar "text") (PVar "call")) (EMatch (EApp (EApp (EApp (EVar "elementSaid") (EVar "element")) (EVar "text")) (EVar "call")) (arm (PCon "Strayed") ((GBool (EApp (EVar "linkless") (EVar "element")))) (EVar "Outside")) (arm (PVar "said") () (EVar "said"))))
(DTypeSig false "linkless" (TyFun (TyCon "Held") (TyCon "Bool")))
(DFunDef false "linkless" ((PCon "HeldExact" (PCon "Some" (PVar "written")) (PCon "Some" (PVar "followed")) PWild PWild)) (EBinOp "==" (EVar "written") (EVar "followed")))
(DFunDef false "linkless" ((PCon "HeldPattern" (PCon "Some" (PVar "written")) (PCon "Some" (PVar "dir")) PWild PWild)) (EBinOp "==" (EVar "written") (EVar "dir")))
(DFunDef false "linkless" (PWild) (EVar "False"))
(DTypeSig false "elementSaid" (TyFun (TyCon "Held") (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said"))))))
(DFunDef false "elementSaid" ((PCon "HeldAll") PWild PWild) (EVar "Outside"))
(DFunDef false "elementSaid" ((PCon "HeldExact" (PVar "written") (PVar "followed") (PVar "named") (PVar "pointed")) (PVar "text") (PVar "call")) (EApp (EApp (EApp (EVar "exactPlace") (EApp (EApp (EApp (EApp (EVar "HeldExact") (EVar "written")) (EVar "followed")) (EVar "named")) (EVar "pointed"))) (EVar "text")) (EVar "call")))
(DFunDef false "elementSaid" ((PCon "HeldPattern" (PVar "written") (PVar "dir") (PVar "stem") (PVar "pointed")) (PVar "text") (PVar "call")) (EBlock (DoLet false false (PVar "place") (EIf (EBinOp "||" (EFieldAccess (EVar "call") "writes") (EApp (EVar "isSome") (EVar "dir"))) (EVar "dir") (EVar "pointed"))) (DoLet false false (PVar "byWritten") (EMatch (EVar "written") (arm (PCon "Some" (PVar "root")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patternPlaceFrom") (EVar "written")) (EVar "root")) (EVar "place")) (EVar "stem")) (EVar "text")) (EVar "call"))) (arm (PCon "None") () (EVar "Outside")))) (DoLet false false (PVar "byDir") (EMatch (EVar "dir") (arm (PCon "Some" (PVar "root")) ((GBool (EBinOp "&&" (EApp (EVar "refusing") (EVar "byWritten")) (EBinOp "/=" (EVar "written") (EVar "dir"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patternPlaceFrom") (EVar "written")) (EVar "root")) (EVar "dir")) (EVar "stem")) (EVar "text")) (EVar "call"))) (arm PWild () (EVar "Outside")))) (DoExpr (EMatch (EVar "byDir") (arm (PCon "Outside") () (EVar "byWritten")) (arm (PVar "said") () (EVar "said"))))))
(DTypeSig false "refusing" (TyFun (TyCon "Said") (TyCon "Bool")))
(DFunDef false "refusing" ((PCon "Outside")) (EVar "True"))
(DFunDef false "refusing" ((PCon "Strayed")) (EVar "True"))
(DFunDef false "refusing" (PWild) (EVar "False"))
(DTypeSig false "authoritySaid" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Held")) (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Said")))))))
(DFunDef false "authoritySaid" ((PVar "vague") (PVar "elements") (PVar "text") (PVar "call")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PList)) (EVar "best")) (clause ((PVar "best") (PCons (PVar "element") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "elementPlace") (EVar "element")) (EVar "text")) (EVar "call")) (arm (PCon "At" PWild) ((GBool (EVar "vague"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "better") (EVar "best")) (EVar "Inexact"))) (EVar "rest"))) (arm (PCon "At" (PVar "place")) () (EApp (EVar "At") (EVar "place"))) (arm (PCon "Canonical") () (EVar "Canonical")) (arm (PVar "said") () (EApp (EApp (EVar "go") (EApp (EApp (EVar "better") (EVar "best")) (EVar "said"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "Outside")) (EVar "elements"))))
(DTypeSig false "better" (TyFun (TyCon "Said") (TyFun (TyCon "Said") (TyCon "Said"))))
(DFunDef false "better" ((PCon "Failed" (PVar "token") (PVar "said")) PWild) (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")))
(DFunDef false "better" (PWild (PCon "Failed" (PVar "token") (PVar "said"))) (EApp (EApp (EVar "Failed") (EVar "token")) (EVar "said")))
(DFunDef false "better" ((PCon "Outside") (PVar "said")) (EVar "said"))
(DFunDef false "better" ((PCon "Strayed") (PVar "said")) (EIf (EApp (EVar "not") (EApp (EVar "refusing") (EVar "said"))) (EVar "said") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "better" ((PVar "best") PWild) (EVar "best"))
(DTypeSig false "isAll" (TyFun (TyCon "Held") (TyCon "Bool")))
(DFunDef false "isAll" ((PCon "HeldAll")) (EVar "True"))
(DFunDef false "isAll" (PWild) (EVar "False"))
(DTypeSig true "walkStopped" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "walkStopped" ((PVar "token")) (EApp (EApp (EDictApp "elem") (EVar "token")) (EListLit (ELit (LString "ENOENT")) (ELit (LString "ENOTDIR")) (ELit (LString "ELOOP")) (ELit (LString "EACCES")))))
(DTypeSig false "boundsRefuse" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Held"))) (TyFun (TyCon "String") (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))))
(DFunDef false "boundsRefuse" ((PVar "bounds") (PVar "text") (PVar "call")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "elements") (PVar "rest"))) (EBlock (DoLet false false (PVar "refuses") (EIf (EApp (EApp (EVar "anyList") (EVar "isAll")) (EVar "elements")) (EVar "False") (EMatch (EApp (EApp (EApp (EApp (EVar "authoritySaid") (EVar "False")) (EVar "elements")) (EVar "text")) (EVar "call")) (arm (PCon "Outside") () (EVar "True")) (arm (PCon "Strayed") () (EVar "True")) (arm (PCon "Inexact") () (EVar "True")) (arm (PCon "Failed" (PVar "token") PWild) () (EApp (EVar "not") (EApp (EVar "walkStopped") (EVar "token")))) (arm PWild () (EVar "False"))))) (DoExpr (EBinOp "||" (EVar "refuses") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "bounds"))))
(DTypeSig true "heldWithin" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Held"))) (TyFun (TyCon "Held") (TyEffect ("FileRead") (Some "e") (TyCon "Held"))))))
(DFunDef false "heldWithin" (PWild (PList) (PVar "element")) (EVar "element"))
(DFunDef false "heldWithin" (PWild PWild (PCon "HeldAll")) (EVar "HeldAll"))
(DFunDef false "heldWithin" ((PVar "write") (PVar "bounds") (PCon "HeldPattern" (PVar "written") (PVar "dir") (PVar "stem") (PVar "pointed"))) (EBlock (DoLet false false (PVar "call") (ERecordCreate "Call" ((fa "onEntry" (EBinOp "/=" (EVar "stem") (ELit (LString "")))) (fa "writes" (EVar "write"))))) (DoLet false false (PVar "name") (EIf (EBinOp "||" (EBinOp "==" (EVar "stem") (ELit (LString "."))) (EBinOp "==" (EVar "stem") (ELit (LString "..")))) (ELit (LString "x")) (ELit (LString "")))) (DoLet false true (PVar "under") (ELam ((PVar "root")) (EIf (EBinOp "==" (EVar "stem") (ELit (LString ""))) (EVar "root") (EApp (EApp (EVar "appendComponent") (EVar "root")) (EBinOp "++" (EVar "stem") (EVar "name")))))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EVar "leaves") (EVar "bounds")) (EVar "written")) (EVar "dir")) (EApp (EApp (EMethodRef "map") (EVar "under")) (EVar "written"))) (EVar "call")) (EApp (EApp (EApp (EApp (EVar "HeldPattern") (EVar "written")) (EVar "None")) (EVar "stem")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "HeldPattern") (EVar "written")) (EVar "dir")) (EVar "stem")) (EVar "pointed"))))))
(DFunDef false "heldWithin" ((PVar "write") (PVar "bounds") (PCon "HeldExact" (PVar "written") (PVar "followed") (PVar "named") (PVar "pointed"))) (EBlock (DoLet false false (PVar "call") (ERecordCreate "Call" ((fa "onEntry" (EVar "False")) (fa "writes" (EVar "write"))))) (DoLet false false (PVar "gone") (EApp (EApp (EApp (EApp (EApp (EVar "leaves") (EVar "bounds")) (EVar "written")) (EVar "followed")) (EVar "written")) (EVar "call"))) (DoLet false false (PVar "entryGone") (EIf (EBinOp "==" (EVar "named") (EVar "followed")) (EVar "gone") (EApp (EApp (EApp (EApp (EApp (EVar "leaves") (EVar "bounds")) (EVar "written")) (EVar "named")) (EVar "written")) (ERecordUpdate (EVar "call") ((fa "onEntry" (EVar "True"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HeldExact") (EVar "written")) (EIf (EVar "gone") (EVar "None") (EVar "followed"))) (EIf (EVar "entryGone") (EVar "None") (EVar "named"))) (EIf (EVar "gone") (EVar "None") (EVar "pointed"))))))
(DTypeSig false "leaves" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Held"))) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Call") (TyEffect ("FileRead") (Some "e") (TyCon "Bool"))))))))
(DFunDef false "leaves" ((PVar "bounds") (PVar "written") (PVar "form") (PVar "text") (PVar "call")) (EMatch (ETuple (EVar "written") (EVar "text")) (arm (PTuple (PCon "Some" (PVar "own")) PWild) ((GBool (EBinOp "||" (EBinOp "==" (EVar "form") (EVar "written")) (EApp (EVar "textSpecial") (EVar "own"))))) (EVar "False")) (arm (PTuple PWild (PCon "Some" (PVar "path"))) () (EApp (EApp (EApp (EVar "boundsRefuse") (EVar "bounds")) (EVar "path")) (EVar "call"))) (arm PWild () (EVar "True"))))
(DTypeSig false "ownText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "ownText" ((PVar "cwd") (PVar "path") (PVar "text") (PVar "el")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "el") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "el")))) (EBinOp "==" (EApp (EVar "namesDirectory") (EVar "el")) (EApp (EVar "namesDirectory") (EVar "path")))) (EBinOp "==" (EApp (EApp (EVar "writtenText") (EVar "cwd")) (EVar "el")) (EApp (EVar "Some") (EVar "text")))))
(DData Public "Leaf" () ((variant "AsEntry" (ConPos)) (variant "Followed" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Leaf")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AsEntry") (PCon "AsEntry")) () (EVar "True")) (arm (PTuple (PCon "Followed") (PCon "Followed")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "judge" (TyFun (TyCon "String") (TyFun (TyCon "Leaf") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyEffect ("FileRead") (Some "e") (TyCon "Judged")))))))
(DFunDef false "judge" ((PVar "path") (PVar "leaf") (PVar "write") (PVar "authorities")) (EBlock (DoLet false false (PVar "cwd") (EApp (EVar "toOption") (EApp (EVar "canonicalizePath") (ELit (LString "."))))) (DoLet false false (PVar "first") (EMatch (EVar "authorities") (arm (PCons (PCon "Authority" (PVar "elements") PWild PWild) PWild) () (EVar "elements")) (arm (PList) () (EListLit)))) (DoLet false false (PVar "entry") (EIf (EApp (EVar "namesDirectory") (EVar "path")) (EVar "Followed") (EVar "leaf"))) (DoExpr (EMatch (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "writtenText") (EVar "cwd")) (EVar "path"))) (arm (PCon "None") () (EApp (EApp (EVar "Refused") (EVar "first")) (EVar "Unresolved"))) (arm (PCon "Some" (PVar "text")) () (EIf (EApp (EVar "textSpecial") (EVar "text")) (EVar "ByCanonical") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "askAll") (EVar "cwd")) (EVar "path")) (EVar "text")) (EVar "entry")) (EVar "write")) (EVar "authorities"))))))))
(DTypeSig false "askAll" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Leaf") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Authority")) (TyEffect ("FileRead") (Some "e") (TyCon "Judged")))))))))
(DFunDef false "askAll" ((PVar "cwd") (PVar "path") (PVar "text") (PVar "leaf") (PVar "write") (PVar "authorities")) (ELetGroup ((lgb "vague" (clause () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EApp (EDictApp "any") (EVar "inexact")) (EVar "cwd"))))) (lgb "call" (clause () (ERecordCreate "Call" ((fa "onEntry" (EBinOp "==" (EVar "leaf") (EVar "AsEntry"))) (fa "writes" (EVar "write")))))) (lgb "go" (clause ((PVar "so") (PList)) (EMatch (ETuple (EFieldAccess (EVar "so") "strayed") (EFieldAccess (EVar "so") "fault") (EFieldAccess (EVar "so") "held")) (arm (PTuple (PCon "Some" (PTuple (PVar "elements") (PVar "said"))) PWild PWild) () (EApp (EApp (EVar "Refused") (EVar "elements")) (EVar "said"))) (arm PWild ((GBool (EFieldAccess (EVar "so") "canonical"))) (EVar "ByCanonical")) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PVar "token") (PVar "said"))) PWild) () (EApp (EApp (EVar "HostFailed") (EVar "token")) (EVar "said"))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" PWild)) () (EVar "Admitted")) (arm (PTuple (PCon "None") (PCon "None") (PCon "None")) () (EVar "Plain")))) (clause ((PVar "so") (PCons (PCon "Authority" (PVar "elements") (PVar "fixed") (PVar "own")) (PVar "rest"))) (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "isAll")) (EVar "fixed")) (EBinOp "&&" (EVar "own") (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "ownText") (EVar "cwd")) (EVar "path")) (EVar "text"))) (EVar "elements")))) (EApp (EApp (EVar "go") (EVar "so")) (EVar "rest")) (EMatch (EApp (EApp (EApp (EApp (EVar "authoritySaid") (EVar "vague")) (EVar "fixed")) (EVar "text")) (EVar "call")) (arm (PCon "Canonical") () (EApp (EApp (EVar "go") (ERecordUpdate (EVar "so") ((fa "canonical" (EVar "True"))))) (EVar "rest"))) (arm (PCon "Failed" (PVar "token") (PVar "said")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "faulted") (EVar "token")) (EVar "said")) (EVar "so"))) (EVar "rest"))) (arm (PCon "At" (PVar "place")) () (EMatch (EFieldAccess (EVar "so") "held") (arm (PCon "Some" (PVar "other")) ((GBool (EBinOp "/=" (EVar "other") (EVar "place")))) (EApp (EApp (EVar "go") (ERecordUpdate (EVar "so") ((fa "strayed" (EApp (EVar "Some") (ETuple (EVar "elements") (EVar "Strayed"))))))) (EVar "rest"))) (arm PWild () (EApp (EApp (EVar "go") (ERecordUpdate (EVar "so") ((fa "held" (EApp (EVar "Some") (EVar "place")))))) (EVar "rest"))))) (arm (PCon "Dangling") ((GBool (EApp (EVar "not") (EVar "write")))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "faulted") (ELit (LString "ENOENT"))) (ELit (LString "No such file or directory"))) (EVar "so"))) (EVar "rest"))) (arm (PCon "Outside") () (EApp (EApp (EVar "Refused") (EVar "elements")) (EVar "Outside"))) (arm (PVar "said") () (EApp (EApp (EVar "go") (ERecordUpdate (EVar "so") ((fa "strayed" (EApp (EVar "Some") (ETuple (EVar "elements") (EVar "said"))))))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "unasked")) (EVar "authorities"))))
(DData Private "Asked" () ((variant "Asked" (ConNamed (field "held" (TyApp (TyCon "Option") (TyCon "String"))) (field "fault" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))) (field "canonical" (TyCon "Bool")) (field "strayed" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Said"))))))) ())
(DTypeSig false "unasked" (TyCon "Asked"))
(DFunDef false "unasked" () (ERecordCreate "Asked" ((fa "held" (EVar "None")) (fa "fault" (EVar "None")) (fa "canonical" (EVar "False")) (fa "strayed" (EVar "None")))))
(DTypeSig false "faulted" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Asked") (TyCon "Asked")))))
(DFunDef false "faulted" ((PVar "token") (PVar "said") (PVar "so")) (EMatch (EFieldAccess (EVar "so") "fault") (arm (PCon "None") () (ERecordUpdate (EVar "so") ((fa "fault" (EApp (EVar "Some") (ETuple (EVar "token") (EVar "said"))))))) (arm (PCon "Some" PWild) () (EVar "so"))))
