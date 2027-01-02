# META
source_lines=1001
stages=DESUGAR,MARK
# SOURCE
-- The policy file `medaka run --policy <file>` reads: what the run may perform,
-- written by whoever starts the program and not by the program.
--
-- The file is TOML.  Its `[agent.capabilities]` table has one key per effect
-- label the run is granted:
--
--   [agent.capabilities]
--   Stdout = true                 # the label's whole domain
--   FileRead = "src/"             # one element of its domain
--   Exec = ["git", "gh"]          # any of these
--
--   [agent.capabilities.Net]      # a product label, one key per axis
--   Host = ["api.github.com"]
--   Method = ["GET"]
--
-- A product label's elements may also be tables of their own, one per element:
-- `Net = { Host = "a.com/*" }`, or `Net = [{ Host = "a.com/*" }, …]`.
--
-- A key that puts a module in front of a label, `"m.Store"`, grants the label
-- that module declares and no other.  The bare `Store` grants the label of
-- every module that has no key of its own.  `medaka manifest` writes the
-- longer key where one row holds two labels of one name.  The module is named
-- as the project names it (`driver.load_records.moduleNameOf`).
--
-- A label with no key is not granted.  Every other table of the file is left
-- alone, so the policy can live in a project's `medaka.toml`; a table under
-- `agent` other than `capabilities` is refused, because a policy that states
-- a rule this reader does not apply must not be read as a policy without it.
--
-- `[package.capabilities]` is what a program states it needs (`medaka manifest`
-- prints one) and grants nothing.  Its labels are kept so that a refusal of one
-- can say the file states the need and not the grant.
--
-- A grant is kept as written and becomes policy entries (`policyEntries`) for
-- the effect it is compared with, whose declared domain says how it reads: an
-- array is one set on a Set domain and one entry per element on any other.

import toml.{Toml(..), TomlValue(..), keySegments, parse, parseKeepingRepeats}
import string.{chars, join, split}
import char.{isDigit}
import list.{findMap, head, init, last, reverse, take, unique}
import frontend.ast.{Decl(..), EffParamTy(..), TyConOrigin(..), bareDecl}
import types.capability_manifest.{FrozenAtom(..), FrozenAuthority(..)}
import types.capability_policy.{
  Permit(..), ioNotGranted, permitAmong, qualifiedLabel
}
import types.effect_domain.{Param(..), dsub}
import types.effect_param_decode.{dtopIn, effectParamProblems, writtenParam}
import types.effect_authority.{Authority(..), GrantShape(..), authGrantShape}
import types.effect_rows.{EffLabel(..), runtimeBoundLabels}
import types.target_profile.{hostLabels}
import support.display_text.{displayText}
import support.char.{isHexDigit}
import support.manifest.{tomlQuoted}
import support.path.{canonicalOrSelf}
import support.util.{typoWithin, lookupAssoc, endsWith, contains}
import map as M

-- The axes one table names, each with some of its elements, or `None` for an
-- axis it grants whole, as one it leaves out is.
export type AxisGrants = List (String, Option (List String))

-- What a policy grants one label: its whole domain, some of its elements, the
-- elements one table of axes describes, or those any of several tables does,
-- each table under its index.
public export data Grant =
  | Whole
  | Elements (List String)
  | Axes AxisGrants
  | Tables (M.Map String AxisGrants)
  deriving (Eq, Debug)

public export data RunPolicy = RunPolicy {
  file : String,
  grants : List (String, Grant),
  declared : List String,
} deriving (Eq, Debug)

-- The policy the text of [file] states, or why it states none.
export
readPolicy : String -> String -> Result String RunPolicy
readPolicy file text = match policyOf file identity text
  Err reason => Err "\{file}: \{reason}"
  Ok policy => Ok policy

-- The policy whose `[agent.capabilities]` holds the lines of [text], which
-- open no table of their own: what `check-policy --allow` states, a line
-- for each label.  A line number in the reason counts the lines of [text].
export
readGrantLines : String -> Result String RunPolicy
readGrantLines = policyOf "--allow" (key => "agent.capabilities.\{key}")

-- The policy of the document [text], each of whose keys stands at [place].
policyOf : String -> (String -> String) -> String -> Result String RunPolicy
policyOf file place text = do
  document <- parseKeepingRepeats text
  let rows = placedRows place document
  grants <- grantsOf rows
  -- `grantsOf` says a repeated grant in a policy's words; whatever else the
  -- document defines twice, a table's header included, `parse` refuses.
  _ <- parse text
  Ok RunPolicy {
    file = file,
    grants = M.entries grants,
    declared = declaredLabels rows,
  }

placedRows : (String -> String) -> Toml -> List (String, TomlValue)
placedRows place (Toml written) =
  map ((key, value) => (place key, value)) written

-- The labels [rows] name under `[package.capabilities]`, in the file's order.
declaredLabels : List (String, TomlValue) -> List String
declaredLabels rows =
  unique
    (filterMap
      ((key, _) => match keySegments key
        "package" :: "capabilities" :: label :: _ => Some label
        _ => None)
      rows)

grantsOf : List (String, TomlValue) -> Result String (M.Map String Grant)
grantsOf rows0 = go rows0 empty
  where
    go [] grants = Ok grants
    go ((key, value) :: rest) grants = match keySegments key
      "agent" :: "capabilities" :: label :: path => do
        _ <- readableKey label
        added <- withGrant label path value grants
        go rest added
      ["agent", "capabilities"] =>
        Err
          "`capabilities` under `[agent]` is a value, and a policy grants in a table; write `[agent.capabilities]` and a line for each label"
      "agent" :: table :: _ =>
        Err
          "`[agent.\{table}]` is not a table `medaka run --policy` reads; it reads `[agent.capabilities]`"
      _ => go rest grants

-- [grants] with what one line of `[agent.capabilities]` grants [label]: [value]
-- for the label itself, or for the axis [path] leads to.
withGrant : String ->
  List String ->
  TomlValue ->
  M.Map String Grant ->
  Result String (M.Map String Grant)
withGrant label [] value grants = do
  grant <- labelGrant label value
  match M.get label grants
    None => Ok (M.insert label grant grants)
    Some (Axes _) => Err (twiceGranted label)
    Some (Tables _) => Err (twiceGranted label)
    Some _ =>
      Err
        "`\{label}` has two lines under `[agent.capabilities]`; write one, with an array for several values"
withGrant label [axis] value grants = do
  elements <- axisElements label axis value
  withAxis label axis elements grants
withGrant label [index, axis] value grants
  | isIndex index = do
    elements <- axisElements label axis value
    withTableAxis label index axis elements grants
  | otherwise = Err (tableInside label)
withGrant label _ _ _ = Err (tableInside label)

tableInside : String -> String
tableInside label =
  "`[agent.capabilities.\{label}]` has a table inside it; an axis of `\{label}` is one key with a string or an array of strings"

-- A key of `[agent.capabilities]` that grants nothing it could mean is refused.
readableKey : String -> Result String Unit
readableKey key = match splitKey key
  (_, "IO") => Err ioNotGranted
  (None, label) if isIndex label =>
    Err
      "`[[agent.capabilities]]` is an array of tables, and a policy has one table of grants; write `[agent.capabilities]`"
  (Some mid, label) if label == ""
    || isNone (stringIndexOf "/" mid) && any (== "") (split "." mid) =>
    Err
      "`\{tomlQuoted key}` under `[agent.capabilities]` is no label a policy grants: a key with a `.` is a module and the label it declares, `\"module.Label\"`"
  _ => Ok ()

-- A key's module, when it names one, and its label.
splitKey : String -> (Option String, String)
splitKey key = match split "." key
  parts@(_ :: _ :: _) =>
    (map (join ".") (init parts), optionOr key (last parts))
  _ => (None, key)

-- The keys of [policy] that name a module, each with that module and label.
export
qualifiedKeys : RunPolicy -> List (String, (String, String))
qualifiedKeys policy =
  filterMap
    ((key, _) => match splitKey key
      (Some mid, label) => Some (key, (mid, label))
      _ => None)
    policy.grants

-- What a run says of the keys of [policy] that grant nothing to the program
-- loaded from [modules]: a key that is no label of the host's and that no
-- module declares.  A misspelt label reads as a grant, and the effect it was
-- meant for is then refused, or not performed at all.
export
labelRemarks : List (String, List Decl) -> RunPolicy -> List String
labelRemarks modules policy =
  let declared =
    flatMap
      ((mid, decls) =>
        filterMap
          (d => match bareDecl d
            DEffect _ name _ _ _ _ => Some (mid, name)
            _ => None)
          decls)
      modules
  let bare = unique ("FFI" :: hostLabels ++ map snd declared)
  let known (key, _) = match splitKey key
    (Some mid, label) => elem (mid, label) declared
    (None, label) => elem label bare
  map
    (grant => labelRemark bare (fst grant))
    (filter (g => not (known g)) policy.grants)

labelRemark : List String -> String -> String
labelRemark bare key =
  let label = snd (splitKey key)
  let near = find (name => isSome (typoWithin 2 name label)) bare
  let meant = match near
    Some name if name /= key => "; did you mean `\{name}`?"
    _ => ""
  "`\{displayText key}` is no effect label of the host's, and no module of this program declares it: the line grants nothing\{meant}"

-- Whether a key segment numbers an element of an array of tables.  A product's
-- axis never reads as one.
isIndex : String -> Bool
isIndex segment = segment /= "" && all isDigit (stringToChars segment)

twiceGranted : String -> String
twiceGranted label =
  "`\{label}` is granted both as a key and as a table under `[agent.capabilities]`; write one of them"

labelGrant : String -> TomlValue -> Result String Grant
labelGrant _ (TBool True) = Ok Whole
labelGrant _ (TString element) = Ok (Elements [element])
labelGrant _ (TArray elements) = Ok (Elements elements)
labelGrant label (TBool False) =
  Err
    "`\{label} = false` grants nothing; leave `\{label}` out of `[agent.capabilities]`"
labelGrant label (TInt _) =
  Err
    "`\{label}` is granted a number; write `true`, a string or an array of strings"

-- The elements of one axis; `None` for `axis = true`, the whole axis.
axisElements : String ->
  String ->
  TomlValue ->
  Result String (Option (List String))
axisElements _ _ (TBool True) = Ok None
axisElements _ _ (TString element) = Ok (Some [element])
axisElements _ _ (TArray elements) = Ok (Some elements)
axisElements label axis _ =
  Err
    "the axis `\{axis}` of `\{label}` is not `true`, a string or an array of strings"

withAxis : String ->
  String ->
  Option (List String) ->
  M.Map String Grant ->
  Result String (M.Map String Grant)
withAxis label axis elements grants = match M.get label grants
  None => Ok (M.insert label (Axes [(axis, elements)]) grants)
  Some (Axes axes) =>
    Ok (M.insert label (Axes (axes ++ [(axis, elements)])) grants)
  Some _ => Err (twiceGranted label)

-- The same for the table numbered [index] of an array of tables.
withTableAxis : String ->
  String ->
  String ->
  Option (List String) ->
  M.Map String Grant ->
  Result String (M.Map String Grant)
withTableAxis label index axis elements grants =
  let withRow tables =
    let axes = optionOr [] (M.get index tables) ++ [(axis, elements)]
    Ok (M.insert label (Tables (M.insert index axes tables)) grants)
  match M.get label grants
    None => withRow M.empty
    Some (Tables tables) => withRow tables
    Some _ => Err (twiceGranted label)

-- The key of [policy] that grants [atom]: the one that names its module, else
-- its bare label.
export
policyKey : RunPolicy -> FrozenAtom -> Option String
policyKey policy atom =
  find
    (key => isSome (lookupAssoc key policy.grants))
    [qualifiedLabel atom, atom.label]

-- Every entry [policy] has for [atom], as the comparison reads it
-- (`types.capability_policy`): the grant of its key, written against the
-- declared domain of its label.  A product's entries number the product of its
-- axes' lengths (`entryCount`); a verdict reads `decidingEntries`.
export
policyEntries : RunPolicy -> FrozenAtom -> List EffParamTy
policyEntries policy atom =
  optionOr [] (map (grantEntries atom.domainTop) (grantOf policy atom))

grantOf : RunPolicy -> FrozenAtom -> Option Grant
grantOf policy atom =
  policyKey policy atom |> flatMap (key => lookupAssoc key policy.grants)

-- How many entries `policyEntries` lists, without listing them.
export
entryCount : RunPolicy -> FrozenAtom -> Int
entryCount policy atom = match (atom.domainTop, grantOf policy atom)
  (PProduct schema, Some (Axes axes)) => tableCount schema axes
  (PProduct schema, Some (Tables tables)) =>
    sum (map (tableCount schema) (M.values tables))
  _ => length (policyEntries policy atom)

tableCount : List (String, Param) -> AxisGrants -> Int
tableCount schema axes =
  fold (n choice => n * length (snd choice)) 1 (axisChoices schema axes)

-- Some of `policyEntries`, enough that `permitAmong` answers for them as it
-- does for all: every one of them is an entry of the policy, so none grants
-- what the policy does not.  Of a product's table they are
--   * its first entry, so that a table with entries has one here;
--   * the first that is no element of the label's domain, if any is;
--   * for each element of [atom]'s authority, one that covers it, if any does.
-- A table's entries are every combination of its axes' values, and an element
-- lies within a combination when each axis does, so a covering entry is found
-- axis by axis.
--
-- An element with a variable on one axis lies within one granted element or
-- none, and entries of several tables are joined along a set axis before they
-- are compared (`dantichain`).  Which axis that is depends on every table, so
-- there the answer is read from all the entries.
export
decidingEntries : List (String, Param) ->
  RunPolicy ->
  FrozenAtom ->
  List EffParamTy
decidingEntries domains policy atom = match (
  atom.domainTop,
  grantOf policy atom,
)
  (PProduct schema, Some (Axes axes)) => tableDeciding domains schema atom axes
  (PProduct schema, Some (Tables tables)) =>
    if M.size tables > 1 && holdsTuple atom.authority then
      policyEntries policy atom
    else
      flatMap (tableDeciding domains schema atom) (M.values tables)
  _ => policyEntries policy atom

holdsTuple : FrozenAuthority -> Bool
holdsTuple authority =
  any
    (member => match member
      FrozenProduct _ => True
      _ => False)
    (authorityMembers authority)

authorityMembers : FrozenAuthority -> List FrozenAuthority
authorityMembers (FrozenJoin members) = flatMap authorityMembers members
authorityMembers authority = [authority]

tableDeciding : List (String, Param) ->
  List (String, Param) ->
  FrozenAtom ->
  AxisGrants ->
  List EffParamTy
tableDeciding domains schema atom axes =
  let choices = axisChoices schema axes
  match traverse firstChoice choices
    None => []
    Some first =>
      let covering =
        filterMap
          (member =>
            traverse
              (coveringChoice domains { atom | authority = member })
              choices)
          (authorityMembers atom.authority)
      map
        EPProduct
        (first :: toList (firstMalformed atom choices first) ++ covering)

firstChoice : (String, List EffParamTy) -> Option (String, EffParamTy)
firstChoice (axis, values) = map (value => (axis, value)) (head values)

-- The value of one axis that covers what [atom] performs there: with every
-- other axis left whole, the axis alone decides.
coveringChoice : List (String, Param) ->
  FrozenAtom ->
  (String, List EffParamTy) ->
  Option (String, EffParamTy)
coveringChoice _ _ (axis, [value@(EPSet _)]) = Some (axis, value)
coveringChoice domains atom (axis, values) =
  let covers value = match permitAmong domains atom [EPProduct [(axis, value)]]
    Permitted => True
    _ => False
  map (value => (axis, value)) (find covers values)

-- The first of a table's entries that is no element of the domain, when its
-- first entry [first] is one: the last axis varies fastest, so it differs from
-- [first] on the last axis that has such a value.
firstMalformed : FrozenAtom ->
  List (String, List EffParamTy) ->
  List (String, EffParamTy) ->
  Option (List (String, EffParamTy))
firstMalformed atom choices first =
  let malformed entry =
    not
      (isEmpty
        (effectParamProblems
          (EffLabel atom.label atom.origin)
          atom.domainTop
          (EPProduct entry)))
  let isBad (axis, value) = malformed [(axis, value)]
  let bad =
    findMap
      ((axis, values) => find isBad (map (value => (axis, value)) values))
      (reverse choices)
  map
    ((axis, value) =>
      map ((a, v) => if a == axis then (a, value) else (a, v)) first)
    bad

-- The bounds [policy] grants at the labels the runtime holds calls to, as
-- (label, elements): what a run held to it may reach.  A label granted whole, or not at all, has none:
-- the first needs no bound and a program that performs the second does not
-- start.  Every element is kept, one that another covers as text too: the
-- runtime compares real paths, and `in/lnk/*` names the files a link leads
-- to, which `in/*` does not.
export
policyFileBounds : List (String, Param) ->
  RunPolicy ->
  List (String, List String)
policyFileBounds domains policy =
  flatMap
    (label => match lookupAssoc label policy.grants
      Some (Elements elements) =>
        let top = dtopIn domains (EffLabel label OriginBuiltin)
        let shapes =
          map
            (e => authGrantShape (AConst (writtenParam top (EPLit e))))
            elements
        let whole =
          any
            (shape => match shape
              GrantTop => True
              _ => False)
            shapes
        let parts =
          unique
            (flatMap
              (shape => match shape
                GrantParts ps _ => ps
                _ => [])
              shapes)
        if whole then
          []
        else if isEmpty parts then
          [(label, [""])]
        else
          [(label, parts)]
      _ => [])
    runtimeBoundLabels

-- The profile the runtime hands to the kernel for a run held to [policy]
-- (`medakaConfineRun`, runtime/medaka_rt.c): one line for each grant of a
-- label the kernel can hold, `R`, `W`, `X` for a label granted whole and
-- `r`, `w`, `x` before one element; `N` for some grant of `Net` and `L` for
-- `FileLink`; and `P` before the policy's file, which a refusal names.  A grant
-- by axes counts as the whole label: the profile may be wider than the policy and
-- never narrower.  The `Err` is an element with a line break in it, which no line
-- can carry, or a NUL, where the text ends for the runtime.
export
policyProfile : RunPolicy -> Result String String
policyProfile policy =
  let fileLines whole one label = match lookupAssoc label policy.grants
    Some (Elements elements) => map (one ++ _) elements
    Some _ => [whole]
    None => []
  let flag line label =
    if isSome (lookupAssoc label policy.grants) then [line] else []
  let carried line =
    isNone (stringIndexOf "\n" line) && isNone (stringIndexOf "\u{0}" line)
  let lines =
    fileLines "R" "r" "FileRead"
      ++ fileLines "W" "w" "FileWrite"
      ++ fileLines "X" "x" "Exec"
      ++ flag "N" "Net"
      ++ flag "L" "FileLink"
      ++ (if carried policy.file then ["P\{policy.file}"] else [])
  if not (all carried lines) then
    Err
      "an element holds a line break or a NUL, which the kernel's profile of the run cannot carry"
  else
    Ok (join "\n" lines)

-- The entries [grant] states for a label whose declared domain is the first
-- argument, as the comparison reads them.
export
grantEntries : Param -> Grant -> List EffParamTy
grantEntries _ Whole = [EPTop]
grantEntries (PSet _) (Elements elements) = [EPSet elements]
grantEntries _ (Elements elements) = map EPLit elements
grantEntries (PProduct schema) (Axes axes) =
  map EPProduct (combinations (axisChoices schema axes))
grantEntries top (Tables tables) =
  flatMap (axes => grantEntries top (Axes axes)) (M.values tables)
grantEntries _ (Axes axes) =
  [EPProduct (map ((axis, xs) => (axis, option EPTop EPSet xs)) axes)]

-- What an entry may say on each axis: one element of an axis that is not a
-- Set, and a Set axis's elements together; an axis granted whole is left out.
-- An axis the label does not have stays in, for the comparison to refuse.
axisChoices : List (String, Param) ->
  AxisGrants ->
  List (String, List EffParamTy)
axisChoices schema axes = filterMap (axisChoice schema) axes

axisChoice : List (String, Param) ->
  (String, Option (List String)) ->
  Option (String, List EffParamTy)
axisChoice schema (axis, elements) = match (elements, lookupAssoc axis schema)
  (None, Some _) => None
  (None, None) => Some (axis, [EPTop])
  (Some xs, Some (PSet _)) => Some (axis, [EPSet xs])
  (Some xs, _) => Some (axis, map EPLit xs)

-- Every choice of one value on each axis, the last axis varying fastest.
combinations : List (String, List EffParamTy) ->
  List (List (String, EffParamTy))
combinations [] = [[]]
combinations ((axis, values) :: rest) =
  let later = combinations rest
  flatMap (value => map ((axis, value) :: _) later) values

-- The warnings `run --policy` prints about grants that are not the bound they
-- look like.  [absolute] gives a path's absolute spelling and [entry] is the
-- program's source file, when it has one.  A remark refuses nothing.  A label
-- granted whole looks like no bound, so only elements are remarked on.
export
policyRemarks : (String -> String) -> Option String -> RunPolicy -> List String
policyRemarks absolute entry policy =
  execWriteRemarks absolute policy
    ++ policyFileRemarks absolute policy
    ++ sourceRemarks absolute entry policy
    ++ startedReadRemarks policy
    ++ startedWriteRemarks policy
    ++ startedDirRemarks policy
    ++ hostRemarks policy
    ++ starRemarks policy

-- What `medaka manifest` says about the manifest it printed as [toml], to
-- whoever decides whether to grant it: where a grant hands authority to
-- something the checker does not see, and where one is not the bound it
-- looks like.  [absolute] and [entry] are as for `policyRemarks`.  A label
-- granted whole is remarked on here and not at a run, where the remark would
-- print every time and nothing in the policy could answer it.  A remark
-- refuses nothing.
export
manifestRemarks : (String -> String) -> Option String -> String -> List String
manifestRemarks absolute entry toml = match readPolicy "" (asGrants toml)
  Err _ => []
  Ok needs =>
    handedOnRemarks needs
      ++ wholeWriteRemarks needs
      ++ linkRemarks needs
      ++ execWriteRemarks absolute needs
      ++ sourceRemarks absolute entry needs
      ++ startedReadRemarks needs
      ++ startedWriteRemarks needs
      ++ startedDirRemarks needs
      ++ hostRemarks needs
      ++ starRemarks needs

-- A manifest's text with its tables named as a policy names them, so that the
-- policy reader gives what a policy of the same lines would grant.
asGrants : String -> String
asGrants toml =
  let needs = "[package.capabilities"
  let renamed line =
    if stringStartsWith needs line then
      "[agent.capabilities" ++ afterPrefix (stringLength needs) line
    else
      line
  join "\n" (map renamed (split "\n" toml))

-- `Exec` and `FFI` hand the manifest to code no row describes.
handedOnRemarks : RunPolicy -> List String
handedOnRemarks needs =
  let has label = isSome (lookupAssoc label needs.grants)
  let exec =
    if has "Exec" then
      [
        "`Exec` hands this manifest on: a program it starts is not checked, and the kernel holds it to the files and the network of this manifest only in a built binary or a run under a policy, on Linux; anywhere else a started program is held by nothing",
      ]
    else
      []
  let foreign =
    if has "FFI" then
      [
        "`FFI` is not a bound: foreign code is not checked and can do what the process can; the kernel holds it to the files and the network of this manifest only in a built binary or a run under a policy, on Linux",
      ]
    else
      []
  exec ++ foreign

-- `FileWrite` with no element admits what the next run reads and what this
-- one starts.
wholeWriteRemarks : RunPolicy -> List String
wholeWriteRemarks needs = match grantedPaths "FileWrite" needs
  None => [
    "`FileWrite` is whole: it admits the program's own source, the policy of the next run and every program `Exec` admits, and on Linux the files under `/proc` that are a running process, which only the kernel's hold refuses; name what the program writes",
  ]
  _ => []

-- A link is followed by whatever opens it.
linkRemarks : RunPolicy -> List String
linkRemarks needs = match lookupAssoc "FileLink" needs.grants
  Some _ => [
    "`FileLink`: a link this program makes may name any file; its own calls are judged by the file a link leads to, and a program that is held to no manifest follows the link wherever it leads",
  ]
  None => []

-- `FileRead` narrowed beside `Exec` granted whole: the elements bound what the
-- program reads, and nothing a program it starts reads.
startedReadRemarks : RunPolicy -> List String
startedReadRemarks policy = match (
  grantedPaths "Exec" policy,
  grantedPaths "FileRead" policy,
)
  (None, Some (_ :: _)) => [
    "`FileRead` is narrowed but `Exec` is granted whole, and a file that may be executed may be read: a program the run starts can read any file; list the programs it may start",
  ]
  _ => []

-- An exact `FileRead` element that a `FileWrite` element also admits, beside
-- any `Exec` grant: the run may put another file in its place, so the kernel
-- holds the element by its directory, which a started program then reads.
startedDirRemarks : RunPolicy -> List String
startedDirRemarks policy =
  let exact = filter (element => not (endsWith "*" element))
  let reads = match grantedPaths "FileRead" policy
    Some elements => exact elements
    None => []
  let writes = match grantedPaths "FileWrite" policy
    Some elements => elements
    None => []
  let replaced read =
    map (write => (read, write)) (find (pathWithin read) writes)
  match (lookupAssoc "Exec" policy.grants, filterMap replaced reads)
    (Some _, (read, write) :: _) => [
      "`FileRead` \{tomlQuoted read} names one file, and `FileWrite` \{tomlQuoted write} lets the run put another in its place: the kernel holds a started program to the file's directory, so it can read every file there; read what the run rewrites from a directory of its own",
    ]
    _ => []

{- | `startedDirRemarks` for an exact `FileRead` element that is a link, or has one
   on its way: the kernel's rule is that of the place it leads to, so that place is
   compared with the write elements.  [absolute] is as for `policyRemarks`. -}
export
ledReadRemarks : (String -> String) -> RunPolicy -> <FileRead> List String
ledReadRemarks absolute policy =
  let elements label = optionOr [] (grantedPaths label policy)
  let writes = elements "FileWrite"
  let isPlain read =
    not (endsWith "*" read) && not (any (pathWithin read) writes)
  let replaced read =
    let place = ledTo linksFollowed (absolute read)
    map
      (write => (read, place, write))
      (find (write => pathWithin place (placed (absolute write))) writes)
  let found =
    if isSome (lookupAssoc "Exec" policy.grants) then
      filterMap replaced (filter isPlain (elements "FileRead"))
    else
      []
  match found
    [] => []
    (read, place, write) :: _ => [
      "`FileRead` \{tomlQuoted read} leads to \{tomlQuoted place}, and `FileWrite` \{tomlQuoted write} lets the run put another file there: the kernel holds a started program to the directory of that file, so it can read every file there; read what the run rewrites from a directory of its own",
    ]

-- Where the absolute path [path] leads: the file it is, or, when it is a link to
-- nothing, the place the link points at, through [left] links at most.
ledTo : Int -> String -> <FileRead> String
ledTo left path = match canonicalizePath path
  Ok real => real
  Err _ =>
    let here = placed path
    match readLink here
      Ok target if left > 0 =>
        ledTo (left - 1) (absoluteIn (parentDir here) target)
      _ => here

linksFollowed : Int
linksFollowed = 40

-- [path] with its directory as the system resolves it, and its last part, a name or
-- a pattern, as it is.
placed : String -> <FileRead> String
placed path =
  let dir = parentDir path
  let real = if dir == "" then "" else canonicalOrSelf dir
  let base = afterPrefix (stringLength dir + 1) path
  if real == "/" then "/\{base}" else "\{real}/\{base}"

-- An exact `FileWrite` element beside any `Exec` grant: the element bounds what
-- the program writes, and the kernel holds a program it starts to the
-- directory, since it has no rule for one name that may not be there yet.
startedWriteRemarks : RunPolicy -> List String
startedWriteRemarks policy =
  let exact = match grantedPaths "FileWrite" policy
    Some elements => filter (element => not (endsWith "*" element)) elements
    None => []
  match (lookupAssoc "Exec" policy.grants, exact)
    (Some _, element :: _) => [
      "`FileWrite` \{tomlQuoted element} names one file, but a program the run starts can write every file in its directory: the kernel holds a started program to a directory at the finest; give what the run writes a directory of its own",
    ]
    _ => []

-- [path] made absolute under the directory [cwd], which is a real path, so
-- that each leading `..` names its parent.
export
absoluteIn : String -> String -> String
absoluteIn cwd path
  | stringStartsWith "/" path = path
  | stringStartsWith "./" path = absoluteIn cwd (afterPrefix 2 path)
  | path == ".." || stringStartsWith "../" path =
    absoluteIn (parentDir cwd) (afterPrefix 3 path)
  | otherwise = "\{cwd}/\{path}"

afterPrefix : Int -> String -> String
afterPrefix n path = stringSlice n (stringLength path) path

parentDir : String -> String
parentDir dir = match stringLastIndexOf "/" dir
  Some i => stringSlice 0 i dir
  None => ""

-- The elements [policy] grants a path label, none when it does not grant it;
-- `None` when it grants the label whole.
grantedPaths : String -> RunPolicy -> Option (List String)
grantedPaths label policy = match lookupAssoc label policy.grants
  Some Whole => None
  Some (Elements elements) =>
    if contains "*" elements then None else Some (filter (/= "") elements)
  _ => Some []

pathWithin : String -> String -> Bool
pathWithin a b = dsub (PPath (Some a)) (PPath (Some b))

-- Whether some file is admitted by both elements.  Two path elements share one
-- exactly when either lies within the other; the runtime resolves a relative
-- element against the working directory, so their absolute spellings count.
overlaps : (String -> String) -> String -> String -> Bool
overlaps absolute a b =
  let related x y = pathWithin x y || pathWithin y x
  related a b || related (absolute a) (absolute b)

execWriteRemarks : (String -> String) -> RunPolicy -> List String
execWriteRemarks absolute policy = match (
  grantedPaths "Exec" policy,
  grantedPaths "FileWrite" policy,
)
  (Some programs, Some writes) =>
    filterMap
      (program =>
        map
          (execWriteRemark program)
          (writeOverlapping absolute program writes))
      programs
  _ => []

-- The write element under which the program the `Exec` element [program]
-- admits can be written.  A bare name is looked up in `PATH`, which no element
-- is known to reach.
writeOverlapping : (String -> String) -> String -> List String -> Option String
writeOverlapping absolute program writes
  | isNone (stringIndexOf "/" program) = None
  | otherwise = find (overlaps absolute program) writes

execWriteRemark : String -> String -> String
execWriteRemark program write =
  "`Exec` \{tomlQuoted program} and `FileWrite` \{tomlQuoted write} overlap: the program can write a file that this `Exec` grant admits and start it, so the grant does not limit which program runs; keep the programs it may start outside every directory it may write"

-- Whether a `FileWrite` element of [policy] admits [path].  A whole grant
-- admits every path and is not an element.
writeAdmits : (String -> String) -> RunPolicy -> String -> Bool
writeAdmits absolute policy path = match grantedPaths "FileWrite" policy
  None => False
  Some elements => any (overlaps absolute path) elements

-- The next run reads the policy again.
policyFileRemarks : (String -> String) -> RunPolicy -> List String
policyFileRemarks absolute policy =
  if writeAdmits absolute policy policy.file then
    [
      "`FileWrite` admits this policy file (\{tomlQuoted policy.file}): a run can change what the next run is granted; keep the policy outside every write grant",
    ]
  else
    []

-- The next run reads the source again.
sourceRemarks : (String -> String) -> Option String -> RunPolicy -> List String
sourceRemarks absolute (Some source) policy
  | writeAdmits absolute policy source = [
    "`FileWrite` admits the program's source file (\{tomlQuoted source}): a run can change the program the next run starts; keep the source outside every write grant",
  ]
  | otherwise = []
sourceRemarks _ None _ = []

-- The next run of any program of the project reads these again: the modules
-- this one imports and the manifests that say how they are read.  [paths]
-- are those files, without the program's own source file.  A manifest is
-- more than a source: `allow-internal` in it lifts a check from every later
-- run.
export
loadedRemarks : (String -> String) -> List String -> RunPolicy -> List String
loadedRemarks absolute paths policy =
  match filter (writeAdmits absolute policy) paths
    [] => []
    admitted =>
      let named = join ", " (map tomlQuoted (take 3 admitted))
      let rest = length admitted - 3
      let more = if rest > 0 then " and \{intToString rest} more" else ""
      [
        "`FileWrite` admits files the program is made of (\{named}\{more}): a run can change what later runs in this project do; keep imported modules and `medaka.toml` outside every write grant",
      ]

-- Every later run and build on this machine reads these again, whatever
-- program it is for: the compiler, its library and the directory where it
-- keeps the programs it prepared and the runtime it compiled.  A kept program
-- is run as it is found, so whoever can write that directory chooses what the
-- next `medaka run` of an unchanged source executes.  [places] pairs what each
-- is called with the spellings of its path; a write element admits a place
-- when it admits that path or one beneath it.
export
machineRemarks : (String -> String) ->
  List (String, List String) ->
  RunPolicy ->
  List String
machineRemarks absolute places policy =
  filterMap (machineRemark absolute policy) places

machineRemark : (String -> String) ->
  RunPolicy ->
  (String, List String) ->
  Option String
machineRemark absolute policy (what, spellings) =
  let admitted path =
    writeAdmits absolute policy path
      || writeAdmits absolute policy (path ++ "/*")
  map
    (path =>
      "`FileWrite` admits \{what} (\{tomlQuoted path}): a run can change what every later run and build on this machine does, of any program and under any policy; keep it outside every write grant")
    (find admitted spellings)

-- The warnings `medaka test --policy` prints.  The kernel holds a test run
-- to nothing, so the remarks about how wide its rules are for a started
-- program do not apply; what applies is that such a program is not held at
-- all.  [absolute] is as for `policyRemarks`.
export
testRemarks : (String -> String) -> RunPolicy -> List String
testRemarks absolute policy =
  let started = match lookupAssoc "Exec" policy.grants
    Some _ => [
      "`Exec`: the kernel does not hold a test run, so a program a test starts is held by nothing and reads and writes what this user can; `medaka run --policy` holds what it starts on Linux",
    ]
    None => []
  execWriteRemarks absolute policy
    ++ policyFileRemarks absolute policy
    ++ hostRemarks policy
    ++ starRemarks policy
    ++ started

-- The host elements [policy] grants `Net`, on the key or on the `Host` axis.
grantedHosts : RunPolicy -> List String
grantedHosts policy =
  let onAxis axes = match lookupAssoc "Host" axes
    Some (Some hosts) => hosts
    _ => []
  match lookupAssoc "Net" policy.grants
    Some (Elements hosts) => hosts
    Some (Axes axes) => onAxis axes
    Some (Tables tables) => flatMap onAxis (M.values tables)
    _ => []

-- A `Net` pattern whose `*` follows a complete host says nothing of other
-- hosts.  The host ends at a `/`, `?` or `#` and at the `]` of a bracketed
-- address; in a bare host it ends at the `:` of a port.  In a URL a `:` ends
-- no host, since `user:password@` may stand before one.  An address written
-- in hexadecimal groups is complete where a group is.  The `//` after a URL's
-- scheme ends no host, and a pattern that is the whole of the host is no
-- bound on it to mistake.
hostRemarks : RunPolicy -> List String
hostRemarks policy = filterMap hostRemarkOf (unique (grantedHosts policy))

hostRemarkOf : String -> Option String
hostRemarkOf pattern =
  let host = afterScheme pattern
  let stem = stringSlice 0 (stringLength host - 1) host
  let closed =
    any (mark => isSome (stringIndexOf mark host)) ["/", "?", "#", "]"]
  if host == "*" || not (endsWith "*" host) || closed then
    None
  else if isNone (stringIndexOf ":" host) then
    Some (hostRemark pattern)
  else if groupsOnly stem then
    if endsInsideGroup stem then Some (addressRemark pattern) else None
  else if host /= pattern then
    Some (userinfoRemark pattern)
  else
    None

-- Whether [stem] is hexadecimal groups and `:` alone, after the `[` that may
-- open an address: the text of an IPv6 address, or of its beginning.
groupsOnly : String -> Bool
groupsOnly stem =
  let bare =
    if stringStartsWith "[" stem then
      stringSlice 1 (stringLength stem) stem
    else
      stem
  bare /= "" && all (c => isHexDigit c || c == ':') (chars bare)

-- Whether [stem] stops inside a group: one to three digits after its last
-- `:`.  A fourth digit completes the group, and so does the `:` itself.
endsInsideGroup : String -> Bool
endsInsideGroup stem =
  let digits = match last (split ":" stem)
    Some group => stringLength group
    None => 0
  digits >= 1 && digits <= 3

-- A URL without its scheme, `a.com/x` of `https://a.com/x`; any other text as
-- it is.
afterScheme : String -> String
afterScheme text = match stringIndexOf "://" text
  Some at => stringSlice (at + 3) (stringLength text) text
  None => text

-- An element with a `*` that is an ordinary character: one before the
-- element's last character, at a built-in label whose elements are patterns,
-- and any at all at `Env`, whose elements are names.  A label a program
-- declares is not remarked: its domain is not the policy's to know.
starRemarks : RunPolicy -> List String
starRemarks policy =
  let named label = match lookupAssoc label policy.grants
    Some (Elements elements) => elements
    _ => []
  let patterned label =
    if label == "Net" then grantedHosts policy else named label
  flatMap
      (label =>
        map (starRemark label) (unique (filter innerStar (patterned label))))
      runtimeBoundLabels
    ++ map
      envStarRemark
      (unique
        (filter (element => isSome (stringIndexOf "*" element)) (named "Env")))

-- Whether [element] has a `*` before its last character.
innerStar : String -> Bool
innerStar "" = False
innerStar element =
  isSome (stringIndexOf "*" (stringSlice 0 (stringLength element - 1) element))

starRemark : String -> String -> String
starRemark label element
  | endsWith "*" element =
    "`\{label}` \{tomlQuoted element} is a pattern by its last `*` alone: a `*` before the end of an element is an ordinary character"
  | otherwise =
    "`\{label}` \{tomlQuoted element} is the one name it spells: only a `*` that ends an element makes a pattern"

envStarRemark : String -> String
envStarRemark element =
  "`Env` \{tomlQuoted element} is the one variable of that name: `Env` takes exact names and no pattern; `Env = true` grants every variable"

addressRemark : String -> String
addressRemark pattern =
  let longer = tomlQuoted "\{stringSlice 0 (stringLength pattern - 1) pattern}f"
  "`Net` \{tomlQuoted pattern} is a text prefix that stops inside a group of an address, and also admits an address that begins \{longer}; end the pattern at a `:`, or grant the exact addresses"

userinfoRemark : String -> String
userinfoRemark pattern =
  let other =
    tomlQuoted "\{stringSlice 0 (stringLength pattern - 1) pattern}@other.net"
  "`Net` \{tomlQuoted pattern} is a text prefix, and also admits a URL such as \{other}, whose host is `other.net`; end the pattern after the `/` that follows the host"

hostRemark : String -> String
hostRemark pattern =
  let stem = stringSlice 0 (stringLength pattern - 1) pattern
  let dot = if endsWith "." stem then "" else "."
  let other = tomlQuoted "\{stem}\{dot}other.net"
  "`Net` \{tomlQuoted pattern} is a text prefix, and also admits a host such as \{other}; grant the exact host names"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "keySegments" false) (mem "parse" false) (mem "parseKeepingRepeats" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "join" false) (mem "split" false))))
(DUse false (UseGroup ("char") ((mem "isDigit" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "init" false) (mem "last" false) (mem "reverse" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffParamTy" true) (mem "TyConOrigin" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "FrozenAtom" true) (mem "FrozenAuthority" true))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "Permit" true) (mem "ioNotGranted" false) (mem "permitAmong" false) (mem "qualifiedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "dsub" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "dtopIn" false) (mem "effectParamProblems" false) (mem "writtenParam" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "GrantShape" true) (mem "authGrantShape" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "runtimeBoundLabels" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "hostLabels" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "tomlQuoted" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "typoWithin" false) (mem "lookupAssoc" false) (mem "endsWith" false) (mem "contains" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeAlias true "AxisGrants" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DData Public "Grant" () ((variant "Whole" (ConPos)) (variant "Elements" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "Axes" (ConPos (TyCon "AxisGrants"))) (variant "Tables" (ConPos (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "AxisGrants"))))) ())
(DImpl true "Eq" ((TyCon "Grant")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Elements" (PVar "$der$a0")) (PCon "Elements" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Axes" (PVar "$der$a0")) (PCon "Axes" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Tables" (PVar "$der$a0")) (PCon "Tables" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Grant")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Whole") () (ELit (LString "Whole"))) (arm (PCon "Elements" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Elements ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Axes" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Axes ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Tables" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Tables ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "RunPolicy" () ((variant "RunPolicy" (ConNamed (field "file" (TyCon "String")) (field "grants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant")))) (field "declared" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "RunPolicy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "RunPolicy" ((rf "file" (PVar "$der$a0")) (rf "grants" (PVar "$der$a1")) (rf "declared" (PVar "$der$a2"))) false) (PRec "RunPolicy" ((rf "file" (PVar "$der$b0")) (rf "grants" (PVar "$der$b1")) (rf "declared" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "RunPolicy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "RunPolicy" ((rf "file" (PVar "$der$a0")) (rf "grants" (PVar "$der$a1")) (rf "declared" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RunPolicy {")) (ELit (LString " file = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", grants = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", declared = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "readPolicy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy")))))
(DFunDef false "readPolicy" ((PVar "file") (PVar "text")) (EMatch (EApp (EApp (EApp (EVar "policyOf") (EVar "file")) (EVar "identity")) (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "policy")) () (EApp (EVar "Ok") (EVar "policy")))))
(DTypeSig true "readGrantLines" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "readGrantLines" () (EApp (EApp (EVar "policyOf") (ELit (LString "--allow"))) (ELam ((PVar "key")) (EBinOp "++" (EBinOp "++" (ELit (LString "agent.capabilities.")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))))
(DTypeSig false "policyOf" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))))
(DFunDef false "policyOf" ((PVar "file") (PVar "place") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseKeepingRepeats") (EVar "text"))) (ELam ((PVar "document")) (ELet false (PVar "rows") (EApp (EApp (EVar "placedRows") (EVar "place")) (EVar "document")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "grantsOf") (EVar "rows"))) (ELam ((PVar "grants")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parse") (EVar "text"))) (ELam (PWild) (EApp (EVar "Ok") (ERecordCreate "RunPolicy" ((fa "file" (EVar "file")) (fa "grants" (EApp (EVar "M.entries") (EVar "grants"))) (fa "declared" (EApp (EVar "declaredLabels") (EVar "rows"))))))))))))))
(DTypeSig false "placedRows" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Toml") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))))))
(DFunDef false "placedRows" ((PVar "place") (PCon "Toml" (PVar "written"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (ETuple (EApp (EVar "place") (EVar "key")) (EVar "value")))) (EVar "written")))
(DTypeSig false "declaredLabels" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredLabels" ((PVar "rows")) (EApp (EVar "unique") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EMatch (EApp (EVar "keySegments") (EVar "key")) (arm (PCons (PLit (LString "package")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") PWild))) () (EApp (EVar "Some") (EVar "label"))) (arm PWild () (EVar "None"))))) (EVar "rows"))))
(DTypeSig false "grantsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "grantsOf" ((PVar "rows0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "grants")) (EApp (EVar "Ok") (EVar "grants"))) (clause ((PCons (PTuple (PVar "key") (PVar "value")) (PVar "rest")) (PVar "grants")) (EMatch (EApp (EVar "keySegments") (EVar "key")) (arm (PCons (PLit (LString "agent")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") (PVar "path")))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readableKey") (EVar "label"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "withGrant") (EVar "label")) (EVar "path")) (EVar "value")) (EVar "grants"))) (ELam ((PVar "added")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "added"))))))) (arm (PList (PLit (LString "agent")) (PLit (LString "capabilities"))) () (EApp (EVar "Err") (ELit (LString "`capabilities` under `[agent]` is a value, and a policy grants in a table; write `[agent.capabilities]` and a line for each label")))) (arm (PCons (PLit (LString "agent")) (PCons (PVar "table") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`[agent.")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "]` is not a table `medaka run --policy` reads; it reads `[agent.capabilities]`"))))) (arm PWild () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "grants"))))))) (EApp (EApp (EVar "go") (EVar "rows0")) (EVar "empty"))))
(DTypeSig false "withGrant" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TomlValue") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant"))))))))
(DFunDef false "withGrant" ((PVar "label") (PList) (PVar "value") (PVar "grants")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "labelGrant") (EVar "label")) (EVar "value"))) (ELam ((PVar "grant")) (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EVar "grants")) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EVar "grant")) (EVar "grants")))) (arm (PCon "Some" (PCon "Axes" PWild)) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label")))) (arm (PCon "Some" (PCon "Tables" PWild)) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` has two lines under `[agent.capabilities]`; write one, with an array for several values")))))))))
(DFunDef false "withGrant" ((PVar "label") (PList (PVar "axis")) (PVar "value") (PVar "grants")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "axisElements") (EVar "label")) (EVar "axis")) (EVar "value"))) (ELam ((PVar "elements")) (EApp (EApp (EApp (EApp (EVar "withAxis") (EVar "label")) (EVar "axis")) (EVar "elements")) (EVar "grants")))))
(DFunDef false "withGrant" ((PVar "label") (PList (PVar "index") (PVar "axis")) (PVar "value") (PVar "grants")) (EIf (EApp (EVar "isIndex") (EVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "axisElements") (EVar "label")) (EVar "axis")) (EVar "value"))) (ELam ((PVar "elements")) (EApp (EApp (EApp (EApp (EApp (EVar "withTableAxis") (EVar "label")) (EVar "index")) (EVar "axis")) (EVar "elements")) (EVar "grants")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "tableInside") (EVar "label"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "withGrant" ((PVar "label") PWild PWild PWild) (EApp (EVar "Err") (EApp (EVar "tableInside") (EVar "label"))))
(DTypeSig false "tableInside" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tableInside" ((PVar "label")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`[agent.capabilities.")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "]` has a table inside it; an axis of `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is one key with a string or an array of strings"))))
(DTypeSig false "readableKey" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "readableKey" ((PVar "key")) (EMatch (EApp (EVar "splitKey") (EVar "key")) (arm (PTuple PWild (PLit (LString "IO"))) () (EApp (EVar "Err") (EVar "ioNotGranted"))) (arm (PTuple (PCon "None") (PVar "label")) ((GBool (EApp (EVar "isIndex") (EVar "label")))) (EApp (EVar "Err") (ELit (LString "`[[agent.capabilities]]` is an array of tables, and a policy has one table of grants; write `[agent.capabilities]`")))) (arm (PTuple (PCon "Some" (PVar "mid")) (PVar "label")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "label") (ELit (LString ""))) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "mid"))) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "mid"))))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "key")))) (ELit (LString "` under `[agent.capabilities]` is no label a policy grants: a key with a `.` is a module and the label it declares, `\"module.Label\"`"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "splitKey" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "splitKey" ((PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "key")) (arm (PAs "parts" (PCons PWild (PCons PWild PWild))) () (ETuple (EApp (EApp (EVar "map") (EApp (EVar "join") (ELit (LString ".")))) (EApp (EVar "init") (EVar "parts"))) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EVar "last") (EVar "parts"))))) (arm PWild () (ETuple (EVar "None") (EVar "key")))))
(DTypeSig true "qualifiedKeys" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "qualifiedKeys" ((PVar "policy")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EMatch (EApp (EVar "splitKey") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "mid")) (PVar "label")) () (EApp (EVar "Some") (ETuple (EVar "key") (ETuple (EVar "mid") (EVar "label"))))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "policy") "grants")))
(DTypeSig true "labelRemarks" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "labelRemarks" ((PVar "modules") (PVar "policy")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild) () (EApp (EVar "Some") (ETuple (EVar "mid") (EVar "name")))) (arm PWild () (EVar "None"))))) (EVar "decls")))) (EVar "modules"))) (DoLet false false (PVar "bare") (EApp (EVar "unique") (EBinOp "::" (ELit (LString "FFI")) (EBinOp "++" (EVar "hostLabels") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "declared")))))) (DoLet false true (PVar "known") (ELam ((PTuple (PVar "key") PWild)) (EMatch (EApp (EVar "splitKey") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "mid")) (PVar "label")) () (EApp (EApp (EVar "elem") (ETuple (EVar "mid") (EVar "label"))) (EVar "declared"))) (arm (PTuple (PCon "None") (PVar "label")) () (EApp (EApp (EVar "elem") (EVar "label")) (EVar "bare")))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "grant")) (EApp (EApp (EVar "labelRemark") (EVar "bare")) (EApp (EVar "fst") (EVar "grant"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EVar "known") (EVar "g"))))) (EFieldAccess (EVar "policy") "grants"))))))
(DTypeSig false "labelRemark" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "labelRemark" ((PVar "bare") (PVar "key")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "snd") (EApp (EVar "splitKey") (EVar "key")))) (DoLet false false (PVar "near") (EApp (EApp (EVar "find") (ELam ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "typoWithin") (ELit (LInt 2))) (EVar "name")) (EVar "label"))))) (EVar "bare"))) (DoLet false false (PVar "meant") (EMatch (EVar "near") (arm (PCon "Some" (PVar "name")) ((GBool (EBinOp "/=" (EVar "name") (EVar "key")))) (EBinOp "++" (EBinOp "++" (ELit (LString "; did you mean `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`?")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EVar "key")))) (ELit (LString "` is no effect label of the host's, and no module of this program declares it: the line grants nothing"))) (EApp (EVar "$core.display") (EVar "meant"))) (ELit (LString ""))))))
(DTypeSig false "isIndex" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIndex" ((PVar "segment")) (EBinOp "&&" (EBinOp "/=" (EVar "segment") (ELit (LString ""))) (EApp (EApp (EVar "all") (EVar "isDigit")) (EApp (EVar "stringToChars") (EVar "segment")))))
(DTypeSig false "twiceGranted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "twiceGranted" ((PVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is granted both as a key and as a table under `[agent.capabilities]`; write one of them"))))
(DTypeSig false "labelGrant" (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "labelGrant" (PWild (PCon "TBool" (PCon "True"))) (EApp (EVar "Ok") (EVar "Whole")))
(DFunDef false "labelGrant" (PWild (PCon "TString" (PVar "element"))) (EApp (EVar "Ok") (EApp (EVar "Elements") (EListLit (EVar "element")))))
(DFunDef false "labelGrant" (PWild (PCon "TArray" (PVar "elements"))) (EApp (EVar "Ok") (EApp (EVar "Elements") (EVar "elements"))))
(DFunDef false "labelGrant" ((PVar "label") (PCon "TBool" (PCon "False"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = false` grants nothing; leave `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` out of `[agent.capabilities]`")))))
(DFunDef false "labelGrant" ((PVar "label") (PCon "TInt" PWild)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is granted a number; write `true`, a string or an array of strings")))))
(DTypeSig false "axisElements" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "axisElements" (PWild PWild (PCon "TBool" (PCon "True"))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "axisElements" (PWild PWild (PCon "TString" (PVar "element"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (EVar "element")))))
(DFunDef false "axisElements" (PWild PWild (PCon "TArray" (PVar "elements"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "elements"))))
(DFunDef false "axisElements" ((PVar "label") (PVar "axis") PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the axis `")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is not `true`, a string or an array of strings")))))
(DTypeSig false "withAxis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant"))))))))
(DFunDef false "withAxis" ((PVar "label") (PVar "axis") (PVar "elements") (PVar "grants")) (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EVar "grants")) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Axes") (EListLit (ETuple (EVar "axis") (EVar "elements"))))) (EVar "grants")))) (arm (PCon "Some" (PCon "Axes" (PVar "axes"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Axes") (EBinOp "++" (EVar "axes") (EListLit (ETuple (EVar "axis") (EVar "elements")))))) (EVar "grants")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label"))))))
(DTypeSig false "withTableAxis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")))))))))
(DFunDef false "withTableAxis" ((PVar "label") (PVar "index") (PVar "axis") (PVar "elements") (PVar "grants")) (EBlock (DoLet false true (PVar "withRow") (ELam ((PVar "tables")) (EBlock (DoLet false false (PVar "axes") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "index")) (EVar "tables"))) (EListLit (ETuple (EVar "axis") (EVar "elements"))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Tables") (EApp (EApp (EApp (EVar "M.insert") (EVar "index")) (EVar "axes")) (EVar "tables")))) (EVar "grants"))))))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EVar "grants")) (arm (PCon "None") () (EApp (EVar "withRow") (EVar "M.empty"))) (arm (PCon "Some" (PCon "Tables" (PVar "tables"))) () (EApp (EVar "withRow") (EVar "tables"))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label"))))))))
(DTypeSig true "policyKey" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "policyKey" ((PVar "policy") (PVar "atom")) (EApp (EApp (EVar "find") (ELam ((PVar "key")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "key")) (EFieldAccess (EVar "policy") "grants"))))) (EListLit (EApp (EVar "qualifiedLabel") (EVar "atom")) (EFieldAccess (EVar "atom") "label"))))
(DTypeSig true "policyEntries" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "policyEntries" ((PVar "policy") (PVar "atom")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "map") (EApp (EVar "grantEntries") (EFieldAccess (EVar "atom") "domainTop"))) (EApp (EApp (EVar "grantOf") (EVar "policy")) (EVar "atom")))))
(DTypeSig false "grantOf" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "Option") (TyCon "Grant")))))
(DFunDef false "grantOf" ((PVar "policy") (PVar "atom")) (EBinOp "|>" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "atom")) (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EApp (EVar "lookupAssoc") (EVar "key")) (EFieldAccess (EVar "policy") "grants"))))))
(DTypeSig true "entryCount" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyCon "Int"))))
(DFunDef false "entryCount" ((PVar "policy") (PVar "atom")) (EMatch (ETuple (EFieldAccess (EVar "atom") "domainTop") (EApp (EApp (EVar "grantOf") (EVar "policy")) (EVar "atom"))) (arm (PTuple (PCon "PProduct" (PVar "schema")) (PCon "Some" (PCon "Axes" (PVar "axes")))) () (EApp (EApp (EVar "tableCount") (EVar "schema")) (EVar "axes"))) (arm (PTuple (PCon "PProduct" (PVar "schema")) (PCon "Some" (PCon "Tables" (PVar "tables")))) () (EApp (EVar "sum") (EApp (EApp (EVar "map") (EApp (EVar "tableCount") (EVar "schema"))) (EApp (EVar "M.values") (EVar "tables"))))) (arm PWild () (EApp (EVar "length") (EApp (EApp (EVar "policyEntries") (EVar "policy")) (EVar "atom"))))))
(DTypeSig false "tableCount" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "AxisGrants") (TyCon "Int"))))
(DFunDef false "tableCount" ((PVar "schema") (PVar "axes")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "choice")) (EBinOp "*" (EVar "n") (EApp (EVar "length") (EApp (EVar "snd") (EVar "choice")))))) (ELit (LInt 1))) (EApp (EApp (EVar "axisChoices") (EVar "schema")) (EVar "axes"))))
(DTypeSig true "decidingEntries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "decidingEntries" ((PVar "domains") (PVar "policy") (PVar "atom")) (EMatch (ETuple (EFieldAccess (EVar "atom") "domainTop") (EApp (EApp (EVar "grantOf") (EVar "policy")) (EVar "atom"))) (arm (PTuple (PCon "PProduct" (PVar "schema")) (PCon "Some" (PCon "Axes" (PVar "axes")))) () (EApp (EApp (EApp (EApp (EVar "tableDeciding") (EVar "domains")) (EVar "schema")) (EVar "atom")) (EVar "axes"))) (arm (PTuple (PCon "PProduct" (PVar "schema")) (PCon "Some" (PCon "Tables" (PVar "tables")))) () (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "M.size") (EVar "tables")) (ELit (LInt 1))) (EApp (EVar "holdsTuple") (EFieldAccess (EVar "atom") "authority"))) (EApp (EApp (EVar "policyEntries") (EVar "policy")) (EVar "atom")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "tableDeciding") (EVar "domains")) (EVar "schema")) (EVar "atom"))) (EApp (EVar "M.values") (EVar "tables"))))) (arm PWild () (EApp (EApp (EVar "policyEntries") (EVar "policy")) (EVar "atom")))))
(DTypeSig false "holdsTuple" (TyFun (TyCon "FrozenAuthority") (TyCon "Bool")))
(DFunDef false "holdsTuple" ((PVar "authority")) (EApp (EApp (EVar "any") (ELam ((PVar "member")) (EMatch (EVar "member") (arm (PCon "FrozenProduct" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EApp (EVar "authorityMembers") (EVar "authority"))))
(DTypeSig false "authorityMembers" (TyFun (TyCon "FrozenAuthority") (TyApp (TyCon "List") (TyCon "FrozenAuthority"))))
(DFunDef false "authorityMembers" ((PCon "FrozenJoin" (PVar "members"))) (EApp (EApp (EVar "flatMap") (EVar "authorityMembers")) (EVar "members")))
(DFunDef false "authorityMembers" ((PVar "authority")) (EListLit (EVar "authority")))
(DTypeSig false "tableDeciding" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "AxisGrants") (TyApp (TyCon "List") (TyCon "EffParamTy")))))))
(DFunDef false "tableDeciding" ((PVar "domains") (PVar "schema") (PVar "atom") (PVar "axes")) (EBlock (DoLet false false (PVar "choices") (EApp (EApp (EVar "axisChoices") (EVar "schema")) (EVar "axes"))) (DoExpr (EMatch (EApp (EApp (EVar "traverse") (EVar "firstChoice")) (EVar "choices")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "first")) () (EBlock (DoLet false false (PVar "covering") (EApp (EApp (EVar "filterMap") (ELam ((PVar "member")) (EApp (EApp (EVar "traverse") (EApp (EApp (EVar "coveringChoice") (EVar "domains")) (ERecordUpdate (EVar "atom") ((fa "authority" (EVar "member")))))) (EVar "choices")))) (EApp (EVar "authorityMembers") (EFieldAccess (EVar "atom") "authority")))) (DoExpr (EApp (EApp (EVar "map") (EVar "EPProduct")) (EBinOp "::" (EVar "first") (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EApp (EVar "firstMalformed") (EVar "atom")) (EVar "choices")) (EVar "first"))) (EVar "covering")))))))))))
(DTypeSig false "firstChoice" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))
(DFunDef false "firstChoice" ((PTuple (PVar "axis") (PVar "values"))) (EApp (EApp (EVar "map") (ELam ((PVar "value")) (ETuple (EVar "axis") (EVar "value")))) (EApp (EVar "head") (EVar "values"))))
(DTypeSig false "coveringChoice" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "FrozenAtom") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))))
(DFunDef false "coveringChoice" (PWild PWild (PTuple (PVar "axis") (PList (PAs "value" (PCon "EPSet" PWild))))) (EApp (EVar "Some") (ETuple (EVar "axis") (EVar "value"))))
(DFunDef false "coveringChoice" ((PVar "domains") (PVar "atom") (PTuple (PVar "axis") (PVar "values"))) (EBlock (DoLet false true (PVar "covers") (ELam ((PVar "value")) (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "atom")) (EListLit (EApp (EVar "EPProduct") (EListLit (ETuple (EVar "axis") (EVar "value")))))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "value")) (ETuple (EVar "axis") (EVar "value")))) (EApp (EApp (EVar "find") (EVar "covers")) (EVar "values"))))))
(DTypeSig false "firstMalformed" (TyFun (TyCon "FrozenAtom") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))))
(DFunDef false "firstMalformed" ((PVar "atom") (PVar "choices") (PVar "first")) (EBlock (DoLet false true (PVar "malformed") (ELam ((PVar "entry")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EApp (EVar "effectParamProblems") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "atom") "label")) (EFieldAccess (EVar "atom") "origin"))) (EFieldAccess (EVar "atom") "domainTop")) (EApp (EVar "EPProduct") (EVar "entry"))))))) (DoLet false true (PVar "isBad") (ELam ((PTuple (PVar "axis") (PVar "value"))) (EApp (EVar "malformed") (EListLit (ETuple (EVar "axis") (EVar "value")))))) (DoLet false false (PVar "bad") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "axis") (PVar "values"))) (EApp (EApp (EVar "find") (EVar "isBad")) (EApp (EApp (EVar "map") (ELam ((PVar "value")) (ETuple (EVar "axis") (EVar "value")))) (EVar "values"))))) (EApp (EVar "reverse") (EVar "choices")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "axis") (PVar "value"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "a") (PVar "v"))) (EIf (EBinOp "==" (EVar "a") (EVar "axis")) (ETuple (EVar "a") (EVar "value")) (ETuple (EVar "a") (EVar "v"))))) (EVar "first")))) (EVar "bad")))))
(DTypeSig true "policyFileBounds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "policyFileBounds" ((PVar "domains") (PVar "policy")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EVar "label")) (EVar "OriginBuiltin")))) (DoLet false false (PVar "shapes") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "authGrantShape") (EApp (EVar "AConst") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EApp (EVar "EPLit") (EVar "e"))))))) (EVar "elements"))) (DoLet false false (PVar "whole") (EApp (EApp (EVar "any") (ELam ((PVar "shape")) (EMatch (EVar "shape") (arm (PCon "GrantTop") () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "shapes"))) (DoLet false false (PVar "parts") (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (ELam ((PVar "shape")) (EMatch (EVar "shape") (arm (PCon "GrantParts" (PVar "ps") PWild) () (EVar "ps")) (arm PWild () (EListLit))))) (EVar "shapes")))) (DoExpr (EIf (EVar "whole") (EListLit) (EIf (EApp (EVar "isEmpty") (EVar "parts")) (EListLit (ETuple (EVar "label") (EListLit (ELit (LString ""))))) (EListLit (ETuple (EVar "label") (EVar "parts")))))))) (arm PWild () (EListLit))))) (EVar "runtimeBoundLabels")))
(DTypeSig true "policyProfile" (TyFun (TyCon "RunPolicy") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "policyProfile" ((PVar "policy")) (EBlock (DoLet false true (PVar "fileLines") (ELam ((PVar "whole")) (ELam ((PVar "one")) (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "one") (EVar "$sec$s")))) (EVar "elements"))) (arm (PCon "Some" PWild) () (EListLit (EVar "whole"))) (arm (PCon "None") () (EListLit))))))) (DoLet false true (PVar "flag") (ELam ((PVar "line")) (ELam ((PVar "label")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants"))) (EListLit (EVar "line")) (EListLit))))) (DoLet false true (PVar "carried") (ELam ((PVar "line")) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "line"))) (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\0"))) (EVar "line")))))) (DoLet false false (PVar "lines") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "R"))) (ELit (LString "r"))) (ELit (LString "FileRead"))) (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "W"))) (ELit (LString "w"))) (ELit (LString "FileWrite")))) (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "X"))) (ELit (LString "x"))) (ELit (LString "Exec")))) (EApp (EApp (EVar "flag") (ELit (LString "N"))) (ELit (LString "Net")))) (EApp (EApp (EVar "flag") (ELit (LString "L"))) (ELit (LString "FileLink")))) (EIf (EApp (EVar "carried") (EFieldAccess (EVar "policy") "file")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "P")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "")))) (EListLit)))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (EVar "carried")) (EVar "lines"))) (EApp (EVar "Err") (ELit (LString "an element holds a line break or a NUL, which the kernel's profile of the run cannot carry"))) (EApp (EVar "Ok") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines")))))))
(DTypeSig true "grantEntries" (TyFun (TyCon "Param") (TyFun (TyCon "Grant") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "grantEntries" (PWild (PCon "Whole")) (EListLit (EVar "EPTop")))
(DFunDef false "grantEntries" ((PCon "PSet" PWild) (PCon "Elements" (PVar "elements"))) (EListLit (EApp (EVar "EPSet") (EVar "elements"))))
(DFunDef false "grantEntries" (PWild (PCon "Elements" (PVar "elements"))) (EApp (EApp (EVar "map") (EVar "EPLit")) (EVar "elements")))
(DFunDef false "grantEntries" ((PCon "PProduct" (PVar "schema")) (PCon "Axes" (PVar "axes"))) (EApp (EApp (EVar "map") (EVar "EPProduct")) (EApp (EVar "combinations") (EApp (EApp (EVar "axisChoices") (EVar "schema")) (EVar "axes")))))
(DFunDef false "grantEntries" ((PVar "top") (PCon "Tables" (PVar "tables"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "axes")) (EApp (EApp (EVar "grantEntries") (EVar "top")) (EApp (EVar "Axes") (EVar "axes"))))) (EApp (EVar "M.values") (EVar "tables"))))
(DFunDef false "grantEntries" (PWild (PCon "Axes" (PVar "axes"))) (EListLit (EApp (EVar "EPProduct") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "axis") (PVar "xs"))) (ETuple (EVar "axis") (EApp (EApp (EApp (EVar "option") (EVar "EPTop")) (EVar "EPSet")) (EVar "xs"))))) (EVar "axes")))))
(DTypeSig false "axisChoices" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "AxisGrants") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy")))))))
(DFunDef false "axisChoices" ((PVar "schema") (PVar "axes")) (EApp (EApp (EVar "filterMap") (EApp (EVar "axisChoice") (EVar "schema"))) (EVar "axes")))
(DTypeSig false "axisChoice" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy")))))))
(DFunDef false "axisChoice" ((PVar "schema") (PTuple (PVar "axis") (PVar "elements"))) (EMatch (ETuple (EVar "elements") (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "schema"))) (arm (PTuple (PCon "None") (PCon "Some" PWild)) () (EVar "None")) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "Some") (ETuple (EVar "axis") (EListLit (EVar "EPTop"))))) (arm (PTuple (PCon "Some" (PVar "xs")) (PCon "Some" (PCon "PSet" PWild))) () (EApp (EVar "Some") (ETuple (EVar "axis") (EListLit (EApp (EVar "EPSet") (EVar "xs")))))) (arm (PTuple (PCon "Some" (PVar "xs")) PWild) () (EApp (EVar "Some") (ETuple (EVar "axis") (EApp (EApp (EVar "map") (EVar "EPLit")) (EVar "xs")))))))
(DTypeSig false "combinations" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))
(DFunDef false "combinations" ((PList)) (EListLit (EListLit)))
(DFunDef false "combinations" ((PCons (PTuple (PVar "axis") (PVar "values")) (PVar "rest"))) (EBlock (DoLet false false (PVar "later") (EApp (EVar "combinations") (EVar "rest"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "value")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "axis") (EVar "value")) (EVar "$sec$s")))) (EVar "later")))) (EVar "values")))))
(DTypeSig true "policyRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "policyRemarks" ((PVar "absolute") (PVar "entry") (PVar "policy")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "execWriteRemarks") (EVar "absolute")) (EVar "policy")) (EApp (EApp (EVar "policyFileRemarks") (EVar "absolute")) (EVar "policy"))) (EApp (EApp (EApp (EVar "sourceRemarks") (EVar "absolute")) (EVar "entry")) (EVar "policy"))) (EApp (EVar "startedReadRemarks") (EVar "policy"))) (EApp (EVar "startedWriteRemarks") (EVar "policy"))) (EApp (EVar "startedDirRemarks") (EVar "policy"))) (EApp (EVar "hostRemarks") (EVar "policy"))) (EApp (EVar "starRemarks") (EVar "policy"))))
(DTypeSig true "manifestRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "manifestRemarks" ((PVar "absolute") (PVar "entry") (PVar "toml")) (EMatch (EApp (EApp (EVar "readPolicy") (ELit (LString ""))) (EApp (EVar "asGrants") (EVar "toml"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "needs")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "handedOnRemarks") (EVar "needs")) (EApp (EVar "wholeWriteRemarks") (EVar "needs"))) (EApp (EVar "linkRemarks") (EVar "needs"))) (EApp (EApp (EVar "execWriteRemarks") (EVar "absolute")) (EVar "needs"))) (EApp (EApp (EApp (EVar "sourceRemarks") (EVar "absolute")) (EVar "entry")) (EVar "needs"))) (EApp (EVar "startedReadRemarks") (EVar "needs"))) (EApp (EVar "startedWriteRemarks") (EVar "needs"))) (EApp (EVar "startedDirRemarks") (EVar "needs"))) (EApp (EVar "hostRemarks") (EVar "needs"))) (EApp (EVar "starRemarks") (EVar "needs"))))))
(DTypeSig false "asGrants" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asGrants" ((PVar "toml")) (EBlock (DoLet false false (PVar "needs") (ELit (LString "[package.capabilities"))) (DoLet false true (PVar "renamed") (ELam ((PVar "line")) (EIf (EApp (EApp (EVar "stringStartsWith") (EVar "needs")) (EVar "line")) (EBinOp "++" (ELit (LString "[agent.capabilities")) (EApp (EApp (EVar "afterPrefix") (EApp (EVar "stringLength") (EVar "needs"))) (EVar "line"))) (EVar "line")))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "renamed")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "toml")))))))
(DTypeSig false "handedOnRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "handedOnRemarks" ((PVar "needs")) (EBlock (DoLet false true (PVar "has") (ELam ((PVar "label")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "needs") "grants"))))) (DoLet false false (PVar "exec") (EIf (EApp (EVar "has") (ELit (LString "Exec"))) (EListLit (ELit (LString "`Exec` hands this manifest on: a program it starts is not checked, and the kernel holds it to the files and the network of this manifest only in a built binary or a run under a policy, on Linux; anywhere else a started program is held by nothing"))) (EListLit))) (DoLet false false (PVar "foreign") (EIf (EApp (EVar "has") (ELit (LString "FFI"))) (EListLit (ELit (LString "`FFI` is not a bound: foreign code is not checked and can do what the process can; the kernel holds it to the files and the network of this manifest only in a built binary or a run under a policy, on Linux"))) (EListLit))) (DoExpr (EBinOp "++" (EVar "exec") (EVar "foreign")))))
(DTypeSig false "wholeWriteRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wholeWriteRemarks" ((PVar "needs")) (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "needs")) (arm (PCon "None") () (EListLit (ELit (LString "`FileWrite` is whole: it admits the program's own source, the policy of the next run and every program `Exec` admits, and on Linux the files under `/proc` that are a running process, which only the kernel's hold refuses; name what the program writes")))) (arm PWild () (EListLit))))
(DTypeSig false "linkRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "linkRemarks" ((PVar "needs")) (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "FileLink"))) (EFieldAccess (EVar "needs") "grants")) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "`FileLink`: a link this program makes may name any file; its own calls are judged by the file a link leads to, and a program that is held to no manifest follows the link wherever it leads")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "startedReadRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "startedReadRemarks" ((PVar "policy")) (EMatch (ETuple (EApp (EApp (EVar "grantedPaths") (ELit (LString "Exec"))) (EVar "policy")) (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileRead"))) (EVar "policy"))) (arm (PTuple (PCon "None") (PCon "Some" (PCons PWild PWild))) () (EListLit (ELit (LString "`FileRead` is narrowed but `Exec` is granted whole, and a file that may be executed may be read: a program the run starts can read any file; list the programs it may start")))) (arm PWild () (EListLit))))
(DTypeSig false "startedDirRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "startedDirRemarks" ((PVar "policy")) (EBlock (DoLet false false (PVar "exact") (EApp (EVar "filter") (ELam ((PVar "element")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "element")))))) (DoLet false false (PVar "reads") (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileRead"))) (EVar "policy")) (arm (PCon "Some" (PVar "elements")) () (EApp (EVar "exact") (EVar "elements"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "writes") (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "policy")) (arm (PCon "Some" (PVar "elements")) () (EVar "elements")) (arm (PCon "None") () (EListLit)))) (DoLet false true (PVar "replaced") (ELam ((PVar "read")) (EApp (EApp (EVar "map") (ELam ((PVar "write")) (ETuple (EVar "read") (EVar "write")))) (EApp (EApp (EVar "find") (EApp (EVar "pathWithin") (EVar "read"))) (EVar "writes"))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Exec"))) (EFieldAccess (EVar "policy") "grants")) (EApp (EApp (EVar "filterMap") (EVar "replaced")) (EVar "reads"))) (arm (PTuple (PCon "Some" PWild) (PCons (PTuple (PVar "read") (PVar "write")) PWild)) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FileRead` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "read")))) (ELit (LString " names one file, and `FileWrite` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "write")))) (ELit (LString " lets the run put another in its place: the kernel holds a started program to the file's directory, so it can read every file there; read what the run rewrites from a directory of its own"))))) (arm PWild () (EListLit))))))
(DTypeSig true "ledReadRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ledReadRemarks" ((PVar "absolute") (PVar "policy")) (EBlock (DoLet false true (PVar "elements") (ELam ((PVar "label")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "grantedPaths") (EVar "label")) (EVar "policy"))))) (DoLet false false (PVar "writes") (EApp (EVar "elements") (ELit (LString "FileWrite")))) (DoLet false true (PVar "isPlain") (ELam ((PVar "read")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "read"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "pathWithin") (EVar "read"))) (EVar "writes")))))) (DoLet false true (PVar "replaced") (ELam ((PVar "read")) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EVar "ledTo") (EVar "linksFollowed")) (EApp (EVar "absolute") (EVar "read")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "write")) (ETuple (EVar "read") (EVar "place") (EVar "write")))) (EApp (EApp (EVar "find") (ELam ((PVar "write")) (EApp (EApp (EVar "pathWithin") (EVar "place")) (EApp (EVar "placed") (EApp (EVar "absolute") (EVar "write")))))) (EVar "writes"))))))) (DoLet false false (PVar "found") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Exec"))) (EFieldAccess (EVar "policy") "grants"))) (EApp (EApp (EVar "filterMap") (EVar "replaced")) (EApp (EApp (EVar "filter") (EVar "isPlain")) (EApp (EVar "elements") (ELit (LString "FileRead"))))) (EListLit))) (DoExpr (EMatch (EVar "found") (arm (PList) () (EListLit)) (arm (PCons (PTuple (PVar "read") (PVar "place") (PVar "write")) PWild) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FileRead` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "read")))) (ELit (LString " leads to "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "place")))) (ELit (LString ", and `FileWrite` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "write")))) (ELit (LString " lets the run put another file there: the kernel holds a started program to the directory of that file, so it can read every file there; read what the run rewrites from a directory of its own")))))))))
(DTypeSig false "ledTo" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String")))))
(DFunDef false "ledTo" ((PVar "left") (PVar "path")) (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) () (EVar "real")) (arm (PCon "Err" PWild) () (EBlock (DoLet false false (PVar "here") (EApp (EVar "placed") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "readLink") (EVar "here")) (arm (PCon "Ok" (PVar "target")) ((GBool (EBinOp ">" (EVar "left") (ELit (LInt 0))))) (EApp (EApp (EVar "ledTo") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EApp (EApp (EVar "absoluteIn") (EApp (EVar "parentDir") (EVar "here"))) (EVar "target")))) (arm PWild () (EVar "here"))))))))
(DTypeSig false "linksFollowed" (TyCon "Int"))
(DFunDef false "linksFollowed" () (ELit (LInt 40)))
(DTypeSig false "placed" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "placed" ((PVar "path")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "parentDir") (EVar "path"))) (DoLet false false (PVar "real") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (DoLet false false (PVar "base") (EApp (EApp (EVar "afterPrefix") (EBinOp "+" (EApp (EVar "stringLength") (EVar "dir")) (ELit (LInt 1)))) (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "real") (ELit (LString "/"))) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "")))))))
(DTypeSig false "startedWriteRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "startedWriteRemarks" ((PVar "policy")) (EBlock (DoLet false false (PVar "exact") (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "policy")) (arm (PCon "Some" (PVar "elements")) () (EApp (EApp (EVar "filter") (ELam ((PVar "element")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "element"))))) (EVar "elements"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Exec"))) (EFieldAccess (EVar "policy") "grants")) (EVar "exact")) (arm (PTuple (PCon "Some" PWild) (PCons (PVar "element") PWild)) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "element")))) (ELit (LString " names one file, but a program the run starts can write every file in its directory: the kernel holds a started program to a directory at the finest; give what the run writes a directory of its own"))))) (arm PWild () (EListLit))))))
(DTypeSig true "absoluteIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "absoluteIn" ((PVar "cwd") (PVar "path")) (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "./"))) (EVar "path")) (EApp (EApp (EVar "absoluteIn") (EVar "cwd")) (EApp (EApp (EVar "afterPrefix") (ELit (LInt 2))) (EVar "path"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ".."))) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "../"))) (EVar "path"))) (EApp (EApp (EVar "absoluteIn") (EApp (EVar "parentDir") (EVar "cwd"))) (EApp (EApp (EVar "afterPrefix") (ELit (LInt 3))) (EVar "path"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "afterPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "afterPrefix" ((PVar "n") (PVar "path")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "n")) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" ((PVar "dir")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "/"))) (EVar "dir")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "dir"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "grantedPaths" (TyFun (TyCon "String") (TyFun (TyCon "RunPolicy") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "grantedPaths" ((PVar "label") (PVar "policy")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Whole")) () (EVar "None")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EIf (EApp (EApp (EVar "contains") (ELit (LString "*"))) (EVar "elements")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EVar "elements"))))) (arm PWild () (EApp (EVar "Some") (EListLit)))))
(DTypeSig false "pathWithin" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "pathWithin" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "dsub") (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "a")))) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "b")))))
(DTypeSig false "overlaps" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "overlaps" ((PVar "absolute") (PVar "a") (PVar "b")) (EBlock (DoLet false true (PVar "related") (ELam ((PVar "x")) (ELam ((PVar "y")) (EBinOp "||" (EApp (EApp (EVar "pathWithin") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "pathWithin") (EVar "y")) (EVar "x")))))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "related") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "related") (EApp (EVar "absolute") (EVar "a"))) (EApp (EVar "absolute") (EVar "b")))))))
(DTypeSig false "execWriteRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "execWriteRemarks" ((PVar "absolute") (PVar "policy")) (EMatch (ETuple (EApp (EApp (EVar "grantedPaths") (ELit (LString "Exec"))) (EVar "policy")) (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "policy"))) (arm (PTuple (PCon "Some" (PVar "programs")) (PCon "Some" (PVar "writes"))) () (EApp (EApp (EVar "filterMap") (ELam ((PVar "program")) (EApp (EApp (EVar "map") (EApp (EVar "execWriteRemark") (EVar "program"))) (EApp (EApp (EApp (EVar "writeOverlapping") (EVar "absolute")) (EVar "program")) (EVar "writes"))))) (EVar "programs"))) (arm PWild () (EListLit))))
(DTypeSig false "writeOverlapping" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writeOverlapping" ((PVar "absolute") (PVar "program") (PVar "writes")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "program"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "find") (EApp (EApp (EVar "overlaps") (EVar "absolute")) (EVar "program"))) (EVar "writes")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "execWriteRemark" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "execWriteRemark" ((PVar "program") (PVar "write")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Exec` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "program")))) (ELit (LString " and `FileWrite` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "write")))) (ELit (LString " overlap: the program can write a file that this `Exec` grant admits and start it, so the grant does not limit which program runs; keep the programs it may start outside every directory it may write"))))
(DTypeSig false "writeAdmits" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "writeAdmits" ((PVar "absolute") (PVar "policy") (PVar "path")) (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "policy")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "elements")) () (EApp (EApp (EVar "any") (EApp (EApp (EVar "overlaps") (EVar "absolute")) (EVar "path"))) (EVar "elements")))))
(DTypeSig false "policyFileRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "policyFileRemarks" ((PVar "absolute") (PVar "policy")) (EIf (EApp (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy")) (EFieldAccess (EVar "policy") "file")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` admits this policy file (")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EFieldAccess (EVar "policy") "file")))) (ELit (LString "): a run can change what the next run is granted; keep the policy outside every write grant")))) (EListLit)))
(DTypeSig false "sourceRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceRemarks" ((PVar "absolute") (PCon "Some" (PVar "source")) (PVar "policy")) (EIf (EApp (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy")) (EVar "source")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` admits the program's source file (")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "source")))) (ELit (LString "): a run can change the program the next run starts; keep the source outside every write grant")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "sourceRemarks" (PWild (PCon "None") PWild) (EListLit))
(DTypeSig true "loadedRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "loadedRemarks" ((PVar "absolute") (PVar "paths") (PVar "policy")) (EMatch (EApp (EApp (EVar "filter") (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy"))) (EVar "paths")) (arm (PList) () (EListLit)) (arm (PVar "admitted") () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "tomlQuoted")) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EVar "admitted"))))) (DoLet false false (PVar "rest") (EBinOp "-" (EApp (EVar "length") (EVar "admitted")) (ELit (LInt 3)))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "rest") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "rest")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` admits files the program is made of (")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString "): a run can change what later runs in this project do; keep imported modules and `medaka.toml` outside every write grant")))))))))
(DTypeSig true "machineRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "machineRemarks" ((PVar "absolute") (PVar "places") (PVar "policy")) (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "machineRemark") (EVar "absolute")) (EVar "policy"))) (EVar "places")))
(DTypeSig false "machineRemark" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "machineRemark" ((PVar "absolute") (PVar "policy") (PTuple (PVar "what") (PVar "spellings"))) (EBlock (DoLet false true (PVar "admitted") (ELam ((PVar "path")) (EBinOp "||" (EApp (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy")) (EVar "path")) (EApp (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy")) (EBinOp "++" (EVar "path") (ELit (LString "/*"))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` admits ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "path")))) (ELit (LString "): a run can change what every later run and build on this machine does, of any program and under any policy; keep it outside every write grant"))))) (EApp (EApp (EVar "find") (EVar "admitted")) (EVar "spellings"))))))
(DTypeSig true "testRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "testRemarks" ((PVar "absolute") (PVar "policy")) (EBlock (DoLet false false (PVar "started") (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Exec"))) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "`Exec`: the kernel does not hold a test run, so a program a test starts is held by nothing and reads and writes what this user can; `medaka run --policy` holds what it starts on Linux")))) (arm (PCon "None") () (EListLit)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "execWriteRemarks") (EVar "absolute")) (EVar "policy")) (EApp (EApp (EVar "policyFileRemarks") (EVar "absolute")) (EVar "policy"))) (EApp (EVar "hostRemarks") (EVar "policy"))) (EApp (EVar "starRemarks") (EVar "policy"))) (EVar "started")))))
(DTypeSig false "grantedHosts" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "grantedHosts" ((PVar "policy")) (EBlock (DoLet false true (PVar "onAxis") (ELam ((PVar "axes")) (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Host"))) (EVar "axes")) (arm (PCon "Some" (PCon "Some" (PVar "hosts"))) () (EVar "hosts")) (arm PWild () (EListLit))))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Net"))) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "hosts"))) () (EVar "hosts")) (arm (PCon "Some" (PCon "Axes" (PVar "axes"))) () (EApp (EVar "onAxis") (EVar "axes"))) (arm (PCon "Some" (PCon "Tables" (PVar "tables"))) () (EApp (EApp (EVar "flatMap") (EVar "onAxis")) (EApp (EVar "M.values") (EVar "tables")))) (arm PWild () (EListLit))))))
(DTypeSig false "hostRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hostRemarks" ((PVar "policy")) (EApp (EApp (EVar "filterMap") (EVar "hostRemarkOf")) (EApp (EVar "unique") (EApp (EVar "grantedHosts") (EVar "policy")))))
(DTypeSig false "hostRemarkOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "hostRemarkOf" ((PVar "pattern")) (EBlock (DoLet false false (PVar "host") (EApp (EVar "afterScheme") (EVar "pattern"))) (DoLet false false (PVar "stem") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "host")) (ELit (LInt 1)))) (EVar "host"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "mark")) (EVar "host"))))) (EListLit (ELit (LString "/")) (ELit (LString "?")) (ELit (LString "#")) (ELit (LString "]"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "host") (ELit (LString "*"))) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "host")))) (EVar "closed")) (EVar "None") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString ":"))) (EVar "host"))) (EApp (EVar "Some") (EApp (EVar "hostRemark") (EVar "pattern"))) (EIf (EApp (EVar "groupsOnly") (EVar "stem")) (EIf (EApp (EVar "endsInsideGroup") (EVar "stem")) (EApp (EVar "Some") (EApp (EVar "addressRemark") (EVar "pattern"))) (EVar "None")) (EIf (EBinOp "/=" (EVar "host") (EVar "pattern")) (EApp (EVar "Some") (EApp (EVar "userinfoRemark") (EVar "pattern"))) (EVar "None"))))))))
(DTypeSig false "groupsOnly" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "groupsOnly" ((PVar "stem")) (EBlock (DoLet false false (PVar "bare") (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "["))) (EVar "stem")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "stem"))) (EVar "stem")) (EVar "stem"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EVar "bare") (ELit (LString ""))) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isHexDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ":")))))) (EApp (EVar "chars") (EVar "bare")))))))
(DTypeSig false "endsInsideGroup" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsInsideGroup" ((PVar "stem")) (EBlock (DoLet false false (PVar "digits") (EMatch (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "stem"))) (arm (PCon "Some" (PVar "group")) () (EApp (EVar "stringLength") (EVar "group"))) (arm (PCon "None") () (ELit (LInt 0))))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "digits") (ELit (LInt 1))) (EBinOp "<=" (EVar "digits") (ELit (LInt 3)))))))
(DTypeSig false "afterScheme" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "afterScheme" ((PVar "text")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "://"))) (EVar "text")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 3)))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (arm (PCon "None") () (EVar "text"))))
(DTypeSig false "starRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "starRemarks" ((PVar "policy")) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EVar "elements")) (arm PWild () (EListLit))))) (DoLet false true (PVar "patterned") (ELam ((PVar "label")) (EIf (EBinOp "==" (EVar "label") (ELit (LString "Net"))) (EApp (EVar "grantedHosts") (EVar "policy")) (EApp (EVar "named") (EVar "label"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "label")) (EApp (EApp (EVar "map") (EApp (EVar "starRemark") (EVar "label"))) (EApp (EVar "unique") (EApp (EApp (EVar "filter") (EVar "innerStar")) (EApp (EVar "patterned") (EVar "label"))))))) (EVar "runtimeBoundLabels")) (EApp (EApp (EVar "map") (EVar "envStarRemark")) (EApp (EVar "unique") (EApp (EApp (EVar "filter") (ELam ((PVar "element")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "*"))) (EVar "element"))))) (EApp (EVar "named") (ELit (LString "Env"))))))))))
(DTypeSig false "innerStar" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "innerStar" ((PLit (LString ""))) (EVar "False"))
(DFunDef false "innerStar" ((PVar "element")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "*"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "element")) (ELit (LInt 1)))) (EVar "element")))))
(DTypeSig false "starRemark" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "starRemark" ((PVar "label") (PVar "element")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "element")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "element")))) (ELit (LString " is a pattern by its last `*` alone: a `*` before the end of an element is an ordinary character"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "element")))) (ELit (LString " is the one name it spells: only a `*` that ends an element makes a pattern"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "envStarRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "envStarRemark" ((PVar "element")) (EBinOp "++" (EBinOp "++" (ELit (LString "`Env` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "element")))) (ELit (LString " is the one variable of that name: `Env` takes exact names and no pattern; `Env = true` grants every variable"))))
(DTypeSig false "addressRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "addressRemark" ((PVar "pattern")) (EBlock (DoLet false false (PVar "longer") (EApp (EVar "tomlQuoted") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "pattern")) (ELit (LInt 1)))) (EVar "pattern")))) (ELit (LString "f"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Net` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "pattern")))) (ELit (LString " is a text prefix that stops inside a group of an address, and also admits an address that begins "))) (EApp (EVar "$core.display") (EVar "longer"))) (ELit (LString "; end the pattern at a `:`, or grant the exact addresses"))))))
(DTypeSig false "userinfoRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "userinfoRemark" ((PVar "pattern")) (EBlock (DoLet false false (PVar "other") (EApp (EVar "tomlQuoted") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "pattern")) (ELit (LInt 1)))) (EVar "pattern")))) (ELit (LString "@other.net"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Net` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "pattern")))) (ELit (LString " is a text prefix, and also admits a URL such as "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ", whose host is `other.net`; end the pattern after the `/` that follows the host"))))))
(DTypeSig false "hostRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "hostRemark" ((PVar "pattern")) (EBlock (DoLet false false (PVar "stem") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "pattern")) (ELit (LInt 1)))) (EVar "pattern"))) (DoLet false false (PVar "dot") (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "."))) (EVar "stem")) (ELit (LString "")) (ELit (LString ".")))) (DoLet false false (PVar "other") (EApp (EVar "tomlQuoted") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dot"))) (ELit (LString "other.net"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Net` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "pattern")))) (ELit (LString " is a text prefix, and also admits a host such as "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "; grant the exact host names"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "TomlValue" true) (mem "keySegments" false) (mem "parse" false) (mem "parseKeepingRepeats" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "join" false) (mem "split" false))))
(DUse false (UseGroup ("char") ((mem "isDigit" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "head" false) (mem "init" false) (mem "last" false) (mem "reverse" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffParamTy" true) (mem "TyConOrigin" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "FrozenAtom" true) (mem "FrozenAuthority" true))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "Permit" true) (mem "ioNotGranted" false) (mem "permitAmong" false) (mem "qualifiedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "dsub" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "dtopIn" false) (mem "effectParamProblems" false) (mem "writtenParam" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "GrantShape" true) (mem "authGrantShape" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "runtimeBoundLabels" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "hostLabels" false))))
(DUse false (UseGroup ("support" "display_text") ((mem "displayText" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "tomlQuoted" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "typoWithin" false) (mem "lookupAssoc" false) (mem "endsWith" false) (mem "contains" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeAlias true "AxisGrants" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DData Public "Grant" () ((variant "Whole" (ConPos)) (variant "Elements" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "Axes" (ConPos (TyCon "AxisGrants"))) (variant "Tables" (ConPos (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "AxisGrants"))))) ())
(DImpl true "Eq" ((TyCon "Grant")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Whole") (PCon "Whole")) () (EVar "True")) (arm (PTuple (PCon "Elements" (PVar "$der$a0")) (PCon "Elements" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Axes" (PVar "$der$a0")) (PCon "Axes" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Tables" (PVar "$der$a0")) (PCon "Tables" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Grant")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Whole") () (ELit (LString "Whole"))) (arm (PCon "Elements" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Elements ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Axes" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Axes ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Tables" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Tables ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "RunPolicy" () ((variant "RunPolicy" (ConNamed (field "file" (TyCon "String")) (field "grants" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Grant")))) (field "declared" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "RunPolicy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "RunPolicy" ((rf "file" (PVar "$der$a0")) (rf "grants" (PVar "$der$a1")) (rf "declared" (PVar "$der$a2"))) false) (PRec "RunPolicy" ((rf "file" (PVar "$der$b0")) (rf "grants" (PVar "$der$b1")) (rf "declared" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "RunPolicy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "RunPolicy" ((rf "file" (PVar "$der$a0")) (rf "grants" (PVar "$der$a1")) (rf "declared" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RunPolicy {")) (ELit (LString " file = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", grants = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", declared = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "readPolicy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy")))))
(DFunDef false "readPolicy" ((PVar "file") (PVar "text")) (EMatch (EApp (EApp (EApp (EVar "policyOf") (EVar "file")) (EVar "identity")) (EVar "text")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "policy")) () (EApp (EVar "Ok") (EVar "policy")))))
(DTypeSig true "readGrantLines" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))
(DFunDef false "readGrantLines" () (EApp (EApp (EVar "policyOf") (ELit (LString "--allow"))) (ELam ((PVar "key")) (EBinOp "++" (EBinOp "++" (ELit (LString "agent.capabilities.")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))))))
(DTypeSig false "policyOf" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunPolicy"))))))
(DFunDef false "policyOf" ((PVar "file") (PVar "place") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseKeepingRepeats") (EVar "text"))) (ELam ((PVar "document")) (ELet false (PVar "rows") (EApp (EApp (EVar "placedRows") (EVar "place")) (EVar "document")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "grantsOf") (EVar "rows"))) (ELam ((PVar "grants")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parse") (EVar "text"))) (ELam (PWild) (EApp (EVar "Ok") (ERecordCreate "RunPolicy" ((fa "file" (EVar "file")) (fa "grants" (EApp (EVar "M.entries") (EVar "grants"))) (fa "declared" (EApp (EVar "declaredLabels") (EVar "rows"))))))))))))))
(DTypeSig false "placedRows" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Toml") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))))))
(DFunDef false "placedRows" ((PVar "place") (PCon "Toml" (PVar "written"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (ETuple (EApp (EVar "place") (EVar "key")) (EVar "value")))) (EVar "written")))
(DTypeSig false "declaredLabels" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredLabels" ((PVar "rows")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EMatch (EApp (EVar "keySegments") (EVar "key")) (arm (PCons (PLit (LString "package")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") PWild))) () (EApp (EVar "Some") (EVar "label"))) (arm PWild () (EVar "None"))))) (EVar "rows"))))
(DTypeSig false "grantsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TomlValue"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "grantsOf" ((PVar "rows0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "grants")) (EApp (EVar "Ok") (EVar "grants"))) (clause ((PCons (PTuple (PVar "key") (PVar "value")) (PVar "rest")) (PVar "grants")) (EMatch (EApp (EVar "keySegments") (EVar "key")) (arm (PCons (PLit (LString "agent")) (PCons (PLit (LString "capabilities")) (PCons (PVar "label") (PVar "path")))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readableKey") (EVar "label"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "withGrant") (EVar "label")) (EVar "path")) (EVar "value")) (EVar "grants"))) (ELam ((PVar "added")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "added"))))))) (arm (PList (PLit (LString "agent")) (PLit (LString "capabilities"))) () (EApp (EVar "Err") (ELit (LString "`capabilities` under `[agent]` is a value, and a policy grants in a table; write `[agent.capabilities]` and a line for each label")))) (arm (PCons (PLit (LString "agent")) (PCons (PVar "table") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`[agent.")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "]` is not a table `medaka run --policy` reads; it reads `[agent.capabilities]`"))))) (arm PWild () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "grants"))))))) (EApp (EApp (EVar "go") (EVar "rows0")) (EMethodRef "empty"))))
(DTypeSig false "withGrant" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TomlValue") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant"))))))))
(DFunDef false "withGrant" ((PVar "label") (PList) (PVar "value") (PVar "grants")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "labelGrant") (EVar "label")) (EVar "value"))) (ELam ((PVar "grant")) (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EVar "grants")) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EVar "grant")) (EVar "grants")))) (arm (PCon "Some" (PCon "Axes" PWild)) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label")))) (arm (PCon "Some" (PCon "Tables" PWild)) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` has two lines under `[agent.capabilities]`; write one, with an array for several values")))))))))
(DFunDef false "withGrant" ((PVar "label") (PList (PVar "axis")) (PVar "value") (PVar "grants")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "axisElements") (EVar "label")) (EVar "axis")) (EVar "value"))) (ELam ((PVar "elements")) (EApp (EApp (EApp (EApp (EVar "withAxis") (EVar "label")) (EVar "axis")) (EVar "elements")) (EVar "grants")))))
(DFunDef false "withGrant" ((PVar "label") (PList (PVar "index") (PVar "axis")) (PVar "value") (PVar "grants")) (EIf (EApp (EVar "isIndex") (EMethodRef "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "axisElements") (EVar "label")) (EVar "axis")) (EVar "value"))) (ELam ((PVar "elements")) (EApp (EApp (EApp (EApp (EApp (EVar "withTableAxis") (EVar "label")) (EMethodRef "index")) (EVar "axis")) (EVar "elements")) (EVar "grants")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "tableInside") (EVar "label"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "withGrant" ((PVar "label") PWild PWild PWild) (EApp (EVar "Err") (EApp (EVar "tableInside") (EVar "label"))))
(DTypeSig false "tableInside" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "tableInside" ((PVar "label")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`[agent.capabilities.")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "]` has a table inside it; an axis of `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is one key with a string or an array of strings"))))
(DTypeSig false "readableKey" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "readableKey" ((PVar "key")) (EMatch (EApp (EVar "splitKey") (EVar "key")) (arm (PTuple PWild (PLit (LString "IO"))) () (EApp (EVar "Err") (EVar "ioNotGranted"))) (arm (PTuple (PCon "None") (PVar "label")) ((GBool (EApp (EVar "isIndex") (EVar "label")))) (EApp (EVar "Err") (ELit (LString "`[[agent.capabilities]]` is an array of tables, and a policy has one table of grants; write `[agent.capabilities]`")))) (arm (PTuple (PCon "Some" (PVar "mid")) (PVar "label")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "label") (ELit (LString ""))) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "mid"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "mid"))))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "key")))) (ELit (LString "` under `[agent.capabilities]` is no label a policy grants: a key with a `.` is a module and the label it declares, `\"module.Label\"`"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "splitKey" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "splitKey" ((PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "key")) (arm (PAs "parts" (PCons PWild (PCons PWild PWild))) () (ETuple (EApp (EApp (EMethodRef "map") (EApp (EVar "join") (ELit (LString ".")))) (EApp (EVar "init") (EVar "parts"))) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EVar "last") (EVar "parts"))))) (arm PWild () (ETuple (EVar "None") (EVar "key")))))
(DTypeSig true "qualifiedKeys" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "qualifiedKeys" ((PVar "policy")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EMatch (EApp (EVar "splitKey") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "mid")) (PVar "label")) () (EApp (EVar "Some") (ETuple (EVar "key") (ETuple (EVar "mid") (EVar "label"))))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "policy") "grants")))
(DTypeSig true "labelRemarks" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "labelRemarks" ((PVar "modules") (PVar "policy")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild) () (EApp (EVar "Some") (ETuple (EVar "mid") (EVar "name")))) (arm PWild () (EVar "None"))))) (EVar "decls")))) (EVar "modules"))) (DoLet false false (PVar "bare") (EApp (EVar "unique") (EBinOp "::" (ELit (LString "FFI")) (EBinOp "++" (EVar "hostLabels") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "declared")))))) (DoLet false true (PVar "known") (ELam ((PTuple (PVar "key") PWild)) (EMatch (EApp (EVar "splitKey") (EVar "key")) (arm (PTuple (PCon "Some" (PVar "mid")) (PVar "label")) () (EApp (EApp (EDictApp "elem") (ETuple (EVar "mid") (EVar "label"))) (EVar "declared"))) (arm (PTuple (PCon "None") (PVar "label")) () (EApp (EApp (EDictApp "elem") (EVar "label")) (EVar "bare")))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "grant")) (EApp (EApp (EVar "labelRemark") (EVar "bare")) (EApp (EVar "fst") (EVar "grant"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "g")) (EApp (EVar "not") (EApp (EVar "known") (EVar "g"))))) (EFieldAccess (EVar "policy") "grants"))))))
(DTypeSig false "labelRemark" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "labelRemark" ((PVar "bare") (PVar "key")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "snd") (EApp (EVar "splitKey") (EVar "key")))) (DoLet false false (PVar "near") (EApp (EApp (EDictApp "find") (ELam ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "typoWithin") (ELit (LInt 2))) (EVar "name")) (EVar "label"))))) (EVar "bare"))) (DoLet false false (PVar "meant") (EMatch (EVar "near") (arm (PCon "Some" (PVar "name")) ((GBool (EBinOp "/=" (EVar "name") (EVar "key")))) (EBinOp "++" (EBinOp "++" (ELit (LString "; did you mean `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`?")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "displayText") (EVar "key")))) (ELit (LString "` is no effect label of the host's, and no module of this program declares it: the line grants nothing"))) (EApp (EVar "$core.display") (EVar "meant"))) (ELit (LString ""))))))
(DTypeSig false "isIndex" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIndex" ((PVar "segment")) (EBinOp "&&" (EBinOp "/=" (EVar "segment") (ELit (LString ""))) (EApp (EApp (EDictApp "all") (EVar "isDigit")) (EApp (EVar "stringToChars") (EVar "segment")))))
(DTypeSig false "twiceGranted" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "twiceGranted" ((PVar "label")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is granted both as a key and as a table under `[agent.capabilities]`; write one of them"))))
(DTypeSig false "labelGrant" (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Grant")))))
(DFunDef false "labelGrant" (PWild (PCon "TBool" (PCon "True"))) (EApp (EVar "Ok") (EVar "Whole")))
(DFunDef false "labelGrant" (PWild (PCon "TString" (PVar "element"))) (EApp (EVar "Ok") (EApp (EVar "Elements") (EListLit (EVar "element")))))
(DFunDef false "labelGrant" (PWild (PCon "TArray" (PVar "elements"))) (EApp (EVar "Ok") (EApp (EVar "Elements") (EVar "elements"))))
(DFunDef false "labelGrant" ((PVar "label") (PCon "TBool" (PCon "False"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " = false` grants nothing; leave `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` out of `[agent.capabilities]`")))))
(DFunDef false "labelGrant" ((PVar "label") (PCon "TInt" PWild)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is granted a number; write `true`, a string or an array of strings")))))
(DTypeSig false "axisElements" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "axisElements" (PWild PWild (PCon "TBool" (PCon "True"))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "axisElements" (PWild PWild (PCon "TString" (PVar "element"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (EVar "element")))))
(DFunDef false "axisElements" (PWild PWild (PCon "TArray" (PVar "elements"))) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "elements"))))
(DFunDef false "axisElements" ((PVar "label") (PVar "axis") PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the axis `")) (EApp (EVar "$core.display") (EVar "axis"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` is not `true`, a string or an array of strings")))))
(DTypeSig false "withAxis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant"))))))))
(DFunDef false "withAxis" ((PVar "label") (PVar "axis") (PVar "elements") (PVar "grants")) (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EVar "grants")) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Axes") (EListLit (ETuple (EVar "axis") (EVar "elements"))))) (EVar "grants")))) (arm (PCon "Some" (PCon "Axes" (PVar "axes"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Axes") (EBinOp "++" (EVar "axes") (EListLit (ETuple (EVar "axis") (EVar "elements")))))) (EVar "grants")))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label"))))))
(DTypeSig false "withTableAxis" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Grant")))))))))
(DFunDef false "withTableAxis" ((PVar "label") (PVar "index") (PVar "axis") (PVar "elements") (PVar "grants")) (EBlock (DoLet false true (PVar "withRow") (ELam ((PVar "tables")) (EBlock (DoLet false false (PVar "axes") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EMethodRef "index")) (EVar "tables"))) (EListLit (ETuple (EVar "axis") (EVar "elements"))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "M.insert") (EVar "label")) (EApp (EVar "Tables") (EApp (EApp (EApp (EVar "M.insert") (EMethodRef "index")) (EVar "axes")) (EVar "tables")))) (EVar "grants"))))))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EVar "grants")) (arm (PCon "None") () (EApp (EVar "withRow") (EVar "M.empty"))) (arm (PCon "Some" (PCon "Tables" (PVar "tables"))) () (EApp (EVar "withRow") (EVar "tables"))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EVar "twiceGranted") (EVar "label"))))))))
(DTypeSig true "policyKey" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "policyKey" ((PVar "policy") (PVar "atom")) (EApp (EApp (EDictApp "find") (ELam ((PVar "key")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "key")) (EFieldAccess (EVar "policy") "grants"))))) (EListLit (EApp (EVar "qualifiedLabel") (EVar "atom")) (EFieldAccess (EVar "atom") "label"))))
(DTypeSig true "policyEntries" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "policyEntries" ((PVar "policy") (PVar "atom")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EMethodRef "map") (EApp (EVar "grantEntries") (EFieldAccess (EVar "atom") "domainTop"))) (EApp (EApp (EVar "grantOf") (EVar "policy")) (EVar "atom")))))
(DTypeSig false "grantOf" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "Option") (TyCon "Grant")))))
(DFunDef false "grantOf" ((PVar "policy") (PVar "atom")) (EBinOp "|>" (EApp (EApp (EVar "policyKey") (EVar "policy")) (EVar "atom")) (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EApp (EVar "lookupAssoc") (EVar "key")) (EFieldAccess (EVar "policy") "grants"))))))
(DTypeSig true "entryCount" (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyCon "Int"))))
(DFunDef false "entryCount" ((PVar "policy") (PVar "atom")) (EMatch (ETuple (EFieldAccess (EVar "atom") "domainTop") (EApp (EApp (EVar "grantOf") (EVar "policy")) (EVar "atom"))) (arm (PTuple (PCon "PProduct" (PVar "schema")) (PCon "Some" (PCon "Axes" (PVar "axes")))) () (EApp (EApp (EVar "tableCount") (EVar "schema")) (EVar "axes"))) (arm (PTuple (PCon "PProduct" (PVar "schema")) (PCon "Some" (PCon "Tables" (PVar "tables")))) () (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (EApp (EVar "tableCount") (EVar "schema"))) (EApp (EVar "M.values") (EVar "tables"))))) (arm PWild () (EApp (EMethodRef "length") (EApp (EApp (EVar "policyEntries") (EVar "policy")) (EVar "atom"))))))
(DTypeSig false "tableCount" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "AxisGrants") (TyCon "Int"))))
(DFunDef false "tableCount" ((PVar "schema") (PVar "axes")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "choice")) (EBinOp "*" (EVar "n") (EApp (EMethodRef "length") (EApp (EVar "snd") (EVar "choice")))))) (ELit (LInt 1))) (EApp (EApp (EVar "axisChoices") (EVar "schema")) (EVar "axes"))))
(DTypeSig true "decidingEntries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "decidingEntries" ((PVar "domains") (PVar "policy") (PVar "atom")) (EMatch (ETuple (EFieldAccess (EVar "atom") "domainTop") (EApp (EApp (EVar "grantOf") (EVar "policy")) (EVar "atom"))) (arm (PTuple (PCon "PProduct" (PVar "schema")) (PCon "Some" (PCon "Axes" (PVar "axes")))) () (EApp (EApp (EApp (EApp (EVar "tableDeciding") (EVar "domains")) (EVar "schema")) (EVar "atom")) (EVar "axes"))) (arm (PTuple (PCon "PProduct" (PVar "schema")) (PCon "Some" (PCon "Tables" (PVar "tables")))) () (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "M.size") (EVar "tables")) (ELit (LInt 1))) (EApp (EVar "holdsTuple") (EFieldAccess (EVar "atom") "authority"))) (EApp (EApp (EVar "policyEntries") (EVar "policy")) (EVar "atom")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "tableDeciding") (EVar "domains")) (EVar "schema")) (EVar "atom"))) (EApp (EVar "M.values") (EVar "tables"))))) (arm PWild () (EApp (EApp (EVar "policyEntries") (EVar "policy")) (EVar "atom")))))
(DTypeSig false "holdsTuple" (TyFun (TyCon "FrozenAuthority") (TyCon "Bool")))
(DFunDef false "holdsTuple" ((PVar "authority")) (EApp (EApp (EDictApp "any") (ELam ((PVar "member")) (EMatch (EVar "member") (arm (PCon "FrozenProduct" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (EApp (EVar "authorityMembers") (EVar "authority"))))
(DTypeSig false "authorityMembers" (TyFun (TyCon "FrozenAuthority") (TyApp (TyCon "List") (TyCon "FrozenAuthority"))))
(DFunDef false "authorityMembers" ((PCon "FrozenJoin" (PVar "members"))) (EApp (EApp (EDictApp "flatMap") (EVar "authorityMembers")) (EVar "members")))
(DFunDef false "authorityMembers" ((PVar "authority")) (EListLit (EVar "authority")))
(DTypeSig false "tableDeciding" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "AxisGrants") (TyApp (TyCon "List") (TyCon "EffParamTy")))))))
(DFunDef false "tableDeciding" ((PVar "domains") (PVar "schema") (PVar "atom") (PVar "axes")) (EBlock (DoLet false false (PVar "choices") (EApp (EApp (EVar "axisChoices") (EVar "schema")) (EVar "axes"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "traverse") (EVar "firstChoice")) (EVar "choices")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "first")) () (EBlock (DoLet false false (PVar "covering") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "member")) (EApp (EApp (EMethodRef "traverse") (EApp (EApp (EVar "coveringChoice") (EVar "domains")) (ERecordUpdate (EVar "atom") ((fa "authority" (EVar "member")))))) (EVar "choices")))) (EApp (EVar "authorityMembers") (EFieldAccess (EVar "atom") "authority")))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "EPProduct")) (EBinOp "::" (EVar "first") (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EApp (EVar "firstMalformed") (EVar "atom")) (EVar "choices")) (EVar "first"))) (EVar "covering")))))))))))
(DTypeSig false "firstChoice" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))
(DFunDef false "firstChoice" ((PTuple (PVar "axis") (PVar "values"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "value")) (ETuple (EVar "axis") (EVar "value")))) (EApp (EVar "head") (EVar "values"))))
(DTypeSig false "coveringChoice" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "FrozenAtom") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "EffParamTy")))))))
(DFunDef false "coveringChoice" (PWild PWild (PTuple (PVar "axis") (PList (PAs "value" (PCon "EPSet" PWild))))) (EApp (EVar "Some") (ETuple (EVar "axis") (EVar "value"))))
(DFunDef false "coveringChoice" ((PVar "domains") (PVar "atom") (PTuple (PVar "axis") (PVar "values"))) (EBlock (DoLet false true (PVar "covers") (ELam ((PVar "value")) (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "atom")) (EListLit (EApp (EVar "EPProduct") (EListLit (ETuple (EVar "axis") (EVar "value")))))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "value")) (ETuple (EVar "axis") (EVar "value")))) (EApp (EApp (EDictApp "find") (EVar "covers")) (EVar "values"))))))
(DTypeSig false "firstMalformed" (TyFun (TyCon "FrozenAtom") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))))
(DFunDef false "firstMalformed" ((PVar "atom") (PVar "choices") (PVar "first")) (EBlock (DoLet false true (PVar "malformed") (ELam ((PVar "entry")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EVar "effectParamProblems") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "atom") "label")) (EFieldAccess (EVar "atom") "origin"))) (EFieldAccess (EVar "atom") "domainTop")) (EApp (EVar "EPProduct") (EVar "entry"))))))) (DoLet false true (PVar "isBad") (ELam ((PTuple (PVar "axis") (PVar "value"))) (EApp (EVar "malformed") (EListLit (ETuple (EVar "axis") (EVar "value")))))) (DoLet false false (PVar "bad") (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "axis") (PVar "values"))) (EApp (EApp (EDictApp "find") (EVar "isBad")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "value")) (ETuple (EVar "axis") (EVar "value")))) (EVar "values"))))) (EApp (EVar "reverse") (EVar "choices")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "axis") (PVar "value"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "a") (PVar "v"))) (EIf (EBinOp "==" (EVar "a") (EVar "axis")) (ETuple (EVar "a") (EVar "value")) (ETuple (EVar "a") (EVar "v"))))) (EVar "first")))) (EVar "bad")))))
(DTypeSig true "policyFileBounds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "policyFileBounds" ((PVar "domains") (PVar "policy")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopIn") (EVar "domains")) (EApp (EApp (EVar "EffLabel") (EVar "label")) (EVar "OriginBuiltin")))) (DoLet false false (PVar "shapes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EVar "authGrantShape") (EApp (EVar "AConst") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EApp (EVar "EPLit") (EVar "e"))))))) (EVar "elements"))) (DoLet false false (PVar "whole") (EApp (EApp (EDictApp "any") (ELam ((PVar "shape")) (EMatch (EVar "shape") (arm (PCon "GrantTop") () (EVar "True")) (arm PWild () (EVar "False"))))) (EVar "shapes"))) (DoLet false false (PVar "parts") (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "shape")) (EMatch (EVar "shape") (arm (PCon "GrantParts" (PVar "ps") PWild) () (EVar "ps")) (arm PWild () (EListLit))))) (EVar "shapes")))) (DoExpr (EIf (EVar "whole") (EListLit) (EIf (EApp (EMethodRef "isEmpty") (EVar "parts")) (EListLit (ETuple (EVar "label") (EListLit (ELit (LString ""))))) (EListLit (ETuple (EVar "label") (EVar "parts")))))))) (arm PWild () (EListLit))))) (EVar "runtimeBoundLabels")))
(DTypeSig true "policyProfile" (TyFun (TyCon "RunPolicy") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "policyProfile" ((PVar "policy")) (EBlock (DoLet false true (PVar "fileLines") (ELam ((PVar "whole")) (ELam ((PVar "one")) (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "one") (EVar "$sec$s")))) (EVar "elements"))) (arm (PCon "Some" PWild) () (EListLit (EVar "whole"))) (arm (PCon "None") () (EListLit))))))) (DoLet false true (PVar "flag") (ELam ((PVar "line")) (ELam ((PVar "label")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants"))) (EListLit (EVar "line")) (EListLit))))) (DoLet false true (PVar "carried") (ELam ((PVar "line")) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "line"))) (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\0"))) (EVar "line")))))) (DoLet false false (PVar "lines") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "R"))) (ELit (LString "r"))) (ELit (LString "FileRead"))) (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "W"))) (ELit (LString "w"))) (ELit (LString "FileWrite")))) (EApp (EApp (EApp (EVar "fileLines") (ELit (LString "X"))) (ELit (LString "x"))) (ELit (LString "Exec")))) (EApp (EApp (EVar "flag") (ELit (LString "N"))) (ELit (LString "Net")))) (EApp (EApp (EVar "flag") (ELit (LString "L"))) (ELit (LString "FileLink")))) (EIf (EApp (EVar "carried") (EFieldAccess (EVar "policy") "file")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "P")) (EApp (EVar "$core.display") (EFieldAccess (EVar "policy") "file"))) (ELit (LString "")))) (EListLit)))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EVar "carried")) (EVar "lines"))) (EApp (EVar "Err") (ELit (LString "an element holds a line break or a NUL, which the kernel's profile of the run cannot carry"))) (EApp (EVar "Ok") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines")))))))
(DTypeSig true "grantEntries" (TyFun (TyCon "Param") (TyFun (TyCon "Grant") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "grantEntries" (PWild (PCon "Whole")) (EListLit (EVar "EPTop")))
(DFunDef false "grantEntries" ((PCon "PSet" PWild) (PCon "Elements" (PVar "elements"))) (EListLit (EApp (EVar "EPSet") (EVar "elements"))))
(DFunDef false "grantEntries" (PWild (PCon "Elements" (PVar "elements"))) (EApp (EApp (EMethodRef "map") (EVar "EPLit")) (EVar "elements")))
(DFunDef false "grantEntries" ((PCon "PProduct" (PVar "schema")) (PCon "Axes" (PVar "axes"))) (EApp (EApp (EMethodRef "map") (EVar "EPProduct")) (EApp (EVar "combinations") (EApp (EApp (EVar "axisChoices") (EVar "schema")) (EVar "axes")))))
(DFunDef false "grantEntries" ((PVar "top") (PCon "Tables" (PVar "tables"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "axes")) (EApp (EApp (EVar "grantEntries") (EVar "top")) (EApp (EVar "Axes") (EVar "axes"))))) (EApp (EVar "M.values") (EVar "tables"))))
(DFunDef false "grantEntries" (PWild (PCon "Axes" (PVar "axes"))) (EListLit (EApp (EVar "EPProduct") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "axis") (PVar "xs"))) (ETuple (EVar "axis") (EApp (EApp (EApp (EVar "option") (EVar "EPTop")) (EVar "EPSet")) (EVar "xs"))))) (EVar "axes")))))
(DTypeSig false "axisChoices" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "AxisGrants") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy")))))))
(DFunDef false "axisChoices" ((PVar "schema") (PVar "axes")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "axisChoice") (EVar "schema"))) (EVar "axes")))
(DTypeSig false "axisChoice" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy")))))))
(DFunDef false "axisChoice" ((PVar "schema") (PTuple (PVar "axis") (PVar "elements"))) (EMatch (ETuple (EVar "elements") (EApp (EApp (EVar "lookupAssoc") (EVar "axis")) (EVar "schema"))) (arm (PTuple (PCon "None") (PCon "Some" PWild)) () (EVar "None")) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "Some") (ETuple (EVar "axis") (EListLit (EVar "EPTop"))))) (arm (PTuple (PCon "Some" (PVar "xs")) (PCon "Some" (PCon "PSet" PWild))) () (EApp (EVar "Some") (ETuple (EVar "axis") (EListLit (EApp (EVar "EPSet") (EVar "xs")))))) (arm (PTuple (PCon "Some" (PVar "xs")) PWild) () (EApp (EVar "Some") (ETuple (EVar "axis") (EApp (EApp (EMethodRef "map") (EVar "EPLit")) (EVar "xs")))))))
(DTypeSig false "combinations" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "EffParamTy")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))))
(DFunDef false "combinations" ((PList)) (EListLit (EListLit)))
(DFunDef false "combinations" ((PCons (PTuple (PVar "axis") (PVar "values")) (PVar "rest"))) (EBlock (DoLet false false (PVar "later") (EApp (EVar "combinations") (EVar "rest"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "value")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "axis") (EVar "value")) (EVar "$sec$s")))) (EVar "later")))) (EVar "values")))))
(DTypeSig true "policyRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "policyRemarks" ((PVar "absolute") (PVar "entry") (PVar "policy")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "execWriteRemarks") (EVar "absolute")) (EVar "policy")) (EApp (EApp (EVar "policyFileRemarks") (EVar "absolute")) (EVar "policy"))) (EApp (EApp (EApp (EVar "sourceRemarks") (EVar "absolute")) (EVar "entry")) (EVar "policy"))) (EApp (EVar "startedReadRemarks") (EVar "policy"))) (EApp (EVar "startedWriteRemarks") (EVar "policy"))) (EApp (EVar "startedDirRemarks") (EVar "policy"))) (EApp (EVar "hostRemarks") (EVar "policy"))) (EApp (EVar "starRemarks") (EVar "policy"))))
(DTypeSig true "manifestRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "manifestRemarks" ((PVar "absolute") (PVar "entry") (PVar "toml")) (EMatch (EApp (EApp (EVar "readPolicy") (ELit (LString ""))) (EApp (EVar "asGrants") (EVar "toml"))) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "needs")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "handedOnRemarks") (EVar "needs")) (EApp (EVar "wholeWriteRemarks") (EVar "needs"))) (EApp (EVar "linkRemarks") (EVar "needs"))) (EApp (EApp (EVar "execWriteRemarks") (EVar "absolute")) (EVar "needs"))) (EApp (EApp (EApp (EVar "sourceRemarks") (EVar "absolute")) (EVar "entry")) (EVar "needs"))) (EApp (EVar "startedReadRemarks") (EVar "needs"))) (EApp (EVar "startedWriteRemarks") (EVar "needs"))) (EApp (EVar "startedDirRemarks") (EVar "needs"))) (EApp (EVar "hostRemarks") (EVar "needs"))) (EApp (EVar "starRemarks") (EVar "needs"))))))
(DTypeSig false "asGrants" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asGrants" ((PVar "toml")) (EBlock (DoLet false false (PVar "needs") (ELit (LString "[package.capabilities"))) (DoLet false true (PVar "renamed") (ELam ((PVar "line")) (EIf (EApp (EApp (EVar "stringStartsWith") (EVar "needs")) (EVar "line")) (EBinOp "++" (ELit (LString "[agent.capabilities")) (EApp (EApp (EVar "afterPrefix") (EApp (EVar "stringLength") (EVar "needs"))) (EVar "line"))) (EVar "line")))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "renamed")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "toml")))))))
(DTypeSig false "handedOnRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "handedOnRemarks" ((PVar "needs")) (EBlock (DoLet false true (PVar "has") (ELam ((PVar "label")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "needs") "grants"))))) (DoLet false false (PVar "exec") (EIf (EApp (EVar "has") (ELit (LString "Exec"))) (EListLit (ELit (LString "`Exec` hands this manifest on: a program it starts is not checked, and the kernel holds it to the files and the network of this manifest only in a built binary or a run under a policy, on Linux; anywhere else a started program is held by nothing"))) (EListLit))) (DoLet false false (PVar "foreign") (EIf (EApp (EVar "has") (ELit (LString "FFI"))) (EListLit (ELit (LString "`FFI` is not a bound: foreign code is not checked and can do what the process can; the kernel holds it to the files and the network of this manifest only in a built binary or a run under a policy, on Linux"))) (EListLit))) (DoExpr (EBinOp "++" (EVar "exec") (EVar "foreign")))))
(DTypeSig false "wholeWriteRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wholeWriteRemarks" ((PVar "needs")) (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "needs")) (arm (PCon "None") () (EListLit (ELit (LString "`FileWrite` is whole: it admits the program's own source, the policy of the next run and every program `Exec` admits, and on Linux the files under `/proc` that are a running process, which only the kernel's hold refuses; name what the program writes")))) (arm PWild () (EListLit))))
(DTypeSig false "linkRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "linkRemarks" ((PVar "needs")) (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "FileLink"))) (EFieldAccess (EVar "needs") "grants")) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "`FileLink`: a link this program makes may name any file; its own calls are judged by the file a link leads to, and a program that is held to no manifest follows the link wherever it leads")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "startedReadRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "startedReadRemarks" ((PVar "policy")) (EMatch (ETuple (EApp (EApp (EVar "grantedPaths") (ELit (LString "Exec"))) (EVar "policy")) (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileRead"))) (EVar "policy"))) (arm (PTuple (PCon "None") (PCon "Some" (PCons PWild PWild))) () (EListLit (ELit (LString "`FileRead` is narrowed but `Exec` is granted whole, and a file that may be executed may be read: a program the run starts can read any file; list the programs it may start")))) (arm PWild () (EListLit))))
(DTypeSig false "startedDirRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "startedDirRemarks" ((PVar "policy")) (EBlock (DoLet false false (PVar "exact") (EApp (EMethodRef "filter") (ELam ((PVar "element")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "element")))))) (DoLet false false (PVar "reads") (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileRead"))) (EVar "policy")) (arm (PCon "Some" (PVar "elements")) () (EApp (EVar "exact") (EVar "elements"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "writes") (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "policy")) (arm (PCon "Some" (PVar "elements")) () (EVar "elements")) (arm (PCon "None") () (EListLit)))) (DoLet false true (PVar "replaced") (ELam ((PVar "read")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "write")) (ETuple (EVar "read") (EVar "write")))) (EApp (EApp (EDictApp "find") (EApp (EVar "pathWithin") (EVar "read"))) (EVar "writes"))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Exec"))) (EFieldAccess (EVar "policy") "grants")) (EApp (EApp (EMethodRef "filterMap") (EVar "replaced")) (EVar "reads"))) (arm (PTuple (PCon "Some" PWild) (PCons (PTuple (PVar "read") (PVar "write")) PWild)) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FileRead` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "read")))) (ELit (LString " names one file, and `FileWrite` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "write")))) (ELit (LString " lets the run put another in its place: the kernel holds a started program to the file's directory, so it can read every file there; read what the run rewrites from a directory of its own"))))) (arm PWild () (EListLit))))))
(DTypeSig true "ledReadRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ledReadRemarks" ((PVar "absolute") (PVar "policy")) (EBlock (DoLet false true (PVar "elements") (ELam ((PVar "label")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "grantedPaths") (EVar "label")) (EVar "policy"))))) (DoLet false false (PVar "writes") (EApp (EVar "elements") (ELit (LString "FileWrite")))) (DoLet false true (PVar "isPlain") (ELam ((PVar "read")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "read"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "pathWithin") (EVar "read"))) (EVar "writes")))))) (DoLet false true (PVar "replaced") (ELam ((PVar "read")) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EVar "ledTo") (EVar "linksFollowed")) (EApp (EVar "absolute") (EVar "read")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "write")) (ETuple (EVar "read") (EVar "place") (EVar "write")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "write")) (EApp (EApp (EVar "pathWithin") (EVar "place")) (EApp (EVar "placed") (EApp (EVar "absolute") (EVar "write")))))) (EVar "writes"))))))) (DoLet false false (PVar "found") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Exec"))) (EFieldAccess (EVar "policy") "grants"))) (EApp (EApp (EMethodRef "filterMap") (EVar "replaced")) (EApp (EApp (EMethodRef "filter") (EVar "isPlain")) (EApp (EVar "elements") (ELit (LString "FileRead"))))) (EListLit))) (DoExpr (EMatch (EVar "found") (arm (PList) () (EListLit)) (arm (PCons (PTuple (PVar "read") (PVar "place") (PVar "write")) PWild) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FileRead` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "read")))) (ELit (LString " leads to "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "place")))) (ELit (LString ", and `FileWrite` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "write")))) (ELit (LString " lets the run put another file there: the kernel holds a started program to the directory of that file, so it can read every file there; read what the run rewrites from a directory of its own")))))))))
(DTypeSig false "ledTo" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String")))))
(DFunDef false "ledTo" ((PVar "left") (PVar "path")) (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) () (EVar "real")) (arm (PCon "Err" PWild) () (EBlock (DoLet false false (PVar "here") (EApp (EVar "placed") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "readLink") (EVar "here")) (arm (PCon "Ok" (PVar "target")) ((GBool (EBinOp ">" (EVar "left") (ELit (LInt 0))))) (EApp (EApp (EVar "ledTo") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EApp (EApp (EVar "absoluteIn") (EApp (EVar "parentDir") (EVar "here"))) (EVar "target")))) (arm PWild () (EVar "here"))))))))
(DTypeSig false "linksFollowed" (TyCon "Int"))
(DFunDef false "linksFollowed" () (ELit (LInt 40)))
(DTypeSig false "placed" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "placed" ((PVar "path")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "parentDir") (EVar "path"))) (DoLet false false (PVar "real") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (DoLet false false (PVar "base") (EApp (EApp (EVar "afterPrefix") (EBinOp "+" (EApp (EVar "stringLength") (EVar "dir")) (ELit (LInt 1)))) (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "real") (ELit (LString "/"))) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "")))))))
(DTypeSig false "startedWriteRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "startedWriteRemarks" ((PVar "policy")) (EBlock (DoLet false false (PVar "exact") (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "policy")) (arm (PCon "Some" (PVar "elements")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "element")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "element"))))) (EVar "elements"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Exec"))) (EFieldAccess (EVar "policy") "grants")) (EVar "exact")) (arm (PTuple (PCon "Some" PWild) (PCons (PVar "element") PWild)) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "element")))) (ELit (LString " names one file, but a program the run starts can write every file in its directory: the kernel holds a started program to a directory at the finest; give what the run writes a directory of its own"))))) (arm PWild () (EListLit))))))
(DTypeSig true "absoluteIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "absoluteIn" ((PVar "cwd") (PVar "path")) (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "./"))) (EVar "path")) (EApp (EApp (EVar "absoluteIn") (EVar "cwd")) (EApp (EApp (EVar "afterPrefix") (ELit (LInt 2))) (EVar "path"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ".."))) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "../"))) (EVar "path"))) (EApp (EApp (EVar "absoluteIn") (EApp (EVar "parentDir") (EVar "cwd"))) (EApp (EApp (EVar "afterPrefix") (ELit (LInt 3))) (EVar "path"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cwd"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "afterPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "afterPrefix" ((PVar "n") (PVar "path")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "n")) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path")))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" ((PVar "dir")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "/"))) (EVar "dir")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "dir"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "grantedPaths" (TyFun (TyCon "String") (TyFun (TyCon "RunPolicy") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "grantedPaths" ((PVar "label") (PVar "policy")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Whole")) () (EVar "None")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EIf (EApp (EApp (EVar "contains") (ELit (LString "*"))) (EVar "elements")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EVar "elements"))))) (arm PWild () (EApp (EVar "Some") (EListLit)))))
(DTypeSig false "pathWithin" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "pathWithin" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "dsub") (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "a")))) (EApp (EVar "PPath") (EApp (EVar "Some") (EVar "b")))))
(DTypeSig false "overlaps" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "overlaps" ((PVar "absolute") (PVar "a") (PVar "b")) (EBlock (DoLet false true (PVar "related") (ELam ((PVar "x")) (ELam ((PVar "y")) (EBinOp "||" (EApp (EApp (EVar "pathWithin") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "pathWithin") (EVar "y")) (EVar "x")))))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "related") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "related") (EApp (EVar "absolute") (EVar "a"))) (EApp (EVar "absolute") (EVar "b")))))))
(DTypeSig false "execWriteRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "execWriteRemarks" ((PVar "absolute") (PVar "policy")) (EMatch (ETuple (EApp (EApp (EVar "grantedPaths") (ELit (LString "Exec"))) (EVar "policy")) (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "policy"))) (arm (PTuple (PCon "Some" (PVar "programs")) (PCon "Some" (PVar "writes"))) () (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "program")) (EApp (EApp (EMethodRef "map") (EApp (EVar "execWriteRemark") (EVar "program"))) (EApp (EApp (EApp (EVar "writeOverlapping") (EVar "absolute")) (EVar "program")) (EVar "writes"))))) (EVar "programs"))) (arm PWild () (EListLit))))
(DTypeSig false "writeOverlapping" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writeOverlapping" ((PVar "absolute") (PVar "program") (PVar "writes")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "program"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EDictApp "find") (EApp (EApp (EVar "overlaps") (EVar "absolute")) (EVar "program"))) (EVar "writes")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "execWriteRemark" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "execWriteRemark" ((PVar "program") (PVar "write")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Exec` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "program")))) (ELit (LString " and `FileWrite` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "write")))) (ELit (LString " overlap: the program can write a file that this `Exec` grant admits and start it, so the grant does not limit which program runs; keep the programs it may start outside every directory it may write"))))
(DTypeSig false "writeAdmits" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "writeAdmits" ((PVar "absolute") (PVar "policy") (PVar "path")) (EMatch (EApp (EApp (EVar "grantedPaths") (ELit (LString "FileWrite"))) (EVar "policy")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "elements")) () (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "overlaps") (EVar "absolute")) (EVar "path"))) (EVar "elements")))))
(DTypeSig false "policyFileRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "policyFileRemarks" ((PVar "absolute") (PVar "policy")) (EIf (EApp (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy")) (EFieldAccess (EVar "policy") "file")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` admits this policy file (")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EFieldAccess (EVar "policy") "file")))) (ELit (LString "): a run can change what the next run is granted; keep the policy outside every write grant")))) (EListLit)))
(DTypeSig false "sourceRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourceRemarks" ((PVar "absolute") (PCon "Some" (PVar "source")) (PVar "policy")) (EIf (EApp (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy")) (EVar "source")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` admits the program's source file (")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "source")))) (ELit (LString "): a run can change the program the next run starts; keep the source outside every write grant")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "sourceRemarks" (PWild (PCon "None") PWild) (EListLit))
(DTypeSig true "loadedRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "loadedRemarks" ((PVar "absolute") (PVar "paths") (PVar "policy")) (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy"))) (EVar "paths")) (arm (PList) () (EListLit)) (arm (PVar "admitted") () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "tomlQuoted")) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EVar "admitted"))))) (DoLet false false (PVar "rest") (EBinOp "-" (EApp (EMethodRef "length") (EVar "admitted")) (ELit (LInt 3)))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "rest") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "rest")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` admits files the program is made of (")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString "): a run can change what later runs in this project do; keep imported modules and `medaka.toml` outside every write grant")))))))))
(DTypeSig true "machineRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "machineRemarks" ((PVar "absolute") (PVar "places") (PVar "policy")) (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "machineRemark") (EVar "absolute")) (EVar "policy"))) (EVar "places")))
(DTypeSig false "machineRemark" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "machineRemark" ((PVar "absolute") (PVar "policy") (PTuple (PVar "what") (PVar "spellings"))) (EBlock (DoLet false true (PVar "admitted") (ELam ((PVar "path")) (EBinOp "||" (EApp (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy")) (EVar "path")) (EApp (EApp (EApp (EVar "writeAdmits") (EVar "absolute")) (EVar "policy")) (EBinOp "++" (EVar "path") (ELit (LString "/*"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`FileWrite` admits ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "path")))) (ELit (LString "): a run can change what every later run and build on this machine does, of any program and under any policy; keep it outside every write grant"))))) (EApp (EApp (EDictApp "find") (EVar "admitted")) (EVar "spellings"))))))
(DTypeSig true "testRemarks" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "testRemarks" ((PVar "absolute") (PVar "policy")) (EBlock (DoLet false false (PVar "started") (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Exec"))) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "`Exec`: the kernel does not hold a test run, so a program a test starts is held by nothing and reads and writes what this user can; `medaka run --policy` holds what it starts on Linux")))) (arm (PCon "None") () (EListLit)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "execWriteRemarks") (EVar "absolute")) (EVar "policy")) (EApp (EApp (EVar "policyFileRemarks") (EVar "absolute")) (EVar "policy"))) (EApp (EVar "hostRemarks") (EVar "policy"))) (EApp (EVar "starRemarks") (EVar "policy"))) (EVar "started")))))
(DTypeSig false "grantedHosts" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "grantedHosts" ((PVar "policy")) (EBlock (DoLet false true (PVar "onAxis") (ELam ((PVar "axes")) (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Host"))) (EVar "axes")) (arm (PCon "Some" (PCon "Some" (PVar "hosts"))) () (EVar "hosts")) (arm PWild () (EListLit))))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (ELit (LString "Net"))) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "hosts"))) () (EVar "hosts")) (arm (PCon "Some" (PCon "Axes" (PVar "axes"))) () (EApp (EVar "onAxis") (EVar "axes"))) (arm (PCon "Some" (PCon "Tables" (PVar "tables"))) () (EApp (EApp (EDictApp "flatMap") (EVar "onAxis")) (EApp (EVar "M.values") (EVar "tables")))) (arm PWild () (EListLit))))))
(DTypeSig false "hostRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hostRemarks" ((PVar "policy")) (EApp (EApp (EMethodRef "filterMap") (EVar "hostRemarkOf")) (EApp (EVar "unique") (EApp (EVar "grantedHosts") (EVar "policy")))))
(DTypeSig false "hostRemarkOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "hostRemarkOf" ((PVar "pattern")) (EBlock (DoLet false false (PVar "host") (EApp (EVar "afterScheme") (EVar "pattern"))) (DoLet false false (PVar "stem") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "host")) (ELit (LInt 1)))) (EVar "host"))) (DoLet false false (PVar "closed") (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "mark")) (EVar "host"))))) (EListLit (ELit (LString "/")) (ELit (LString "?")) (ELit (LString "#")) (ELit (LString "]"))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "host") (ELit (LString "*"))) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "host")))) (EVar "closed")) (EVar "None") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "stringIndexOf") (ELit (LString ":"))) (EVar "host"))) (EApp (EVar "Some") (EApp (EVar "hostRemark") (EVar "pattern"))) (EIf (EApp (EVar "groupsOnly") (EVar "stem")) (EIf (EApp (EVar "endsInsideGroup") (EVar "stem")) (EApp (EVar "Some") (EApp (EVar "addressRemark") (EVar "pattern"))) (EVar "None")) (EIf (EBinOp "/=" (EVar "host") (EVar "pattern")) (EApp (EVar "Some") (EApp (EVar "userinfoRemark") (EVar "pattern"))) (EVar "None"))))))))
(DTypeSig false "groupsOnly" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "groupsOnly" ((PVar "stem")) (EBlock (DoLet false false (PVar "bare") (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "["))) (EVar "stem")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "stem"))) (EVar "stem")) (EVar "stem"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EVar "bare") (ELit (LString ""))) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isHexDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ":")))))) (EApp (EVar "chars") (EVar "bare")))))))
(DTypeSig false "endsInsideGroup" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsInsideGroup" ((PVar "stem")) (EBlock (DoLet false false (PVar "digits") (EMatch (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "stem"))) (arm (PCon "Some" (PVar "group")) () (EApp (EVar "stringLength") (EVar "group"))) (arm (PCon "None") () (ELit (LInt 0))))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "digits") (ELit (LInt 1))) (EBinOp "<=" (EVar "digits") (ELit (LInt 3)))))))
(DTypeSig false "afterScheme" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "afterScheme" ((PVar "text")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "://"))) (EVar "text")) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "at") (ELit (LInt 3)))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (arm (PCon "None") () (EVar "text"))))
(DTypeSig false "starRemarks" (TyFun (TyCon "RunPolicy") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "starRemarks" ((PVar "policy")) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "label")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "label")) (EFieldAccess (EVar "policy") "grants")) (arm (PCon "Some" (PCon "Elements" (PVar "elements"))) () (EVar "elements")) (arm PWild () (EListLit))))) (DoLet false true (PVar "patterned") (ELam ((PVar "label")) (EIf (EBinOp "==" (EVar "label") (ELit (LString "Net"))) (EApp (EVar "grantedHosts") (EVar "policy")) (EApp (EVar "named") (EVar "label"))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "label")) (EApp (EApp (EMethodRef "map") (EApp (EVar "starRemark") (EVar "label"))) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filter") (EVar "innerStar")) (EApp (EVar "patterned") (EVar "label"))))))) (EVar "runtimeBoundLabels")) (EApp (EApp (EMethodRef "map") (EVar "envStarRemark")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "element")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "*"))) (EVar "element"))))) (EApp (EVar "named") (ELit (LString "Env"))))))))))
(DTypeSig false "innerStar" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "innerStar" ((PLit (LString ""))) (EVar "False"))
(DFunDef false "innerStar" ((PVar "element")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "*"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "element")) (ELit (LInt 1)))) (EVar "element")))))
(DTypeSig false "starRemark" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "starRemark" ((PVar "label") (PVar "element")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "element")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "element")))) (ELit (LString " is a pattern by its last `*` alone: a `*` before the end of an element is an ordinary character"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "element")))) (ELit (LString " is the one name it spells: only a `*` that ends an element makes a pattern"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "envStarRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "envStarRemark" ((PVar "element")) (EBinOp "++" (EBinOp "++" (ELit (LString "`Env` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "element")))) (ELit (LString " is the one variable of that name: `Env` takes exact names and no pattern; `Env = true` grants every variable"))))
(DTypeSig false "addressRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "addressRemark" ((PVar "pattern")) (EBlock (DoLet false false (PVar "longer") (EApp (EVar "tomlQuoted") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "pattern")) (ELit (LInt 1)))) (EVar "pattern")))) (ELit (LString "f"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Net` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "pattern")))) (ELit (LString " is a text prefix that stops inside a group of an address, and also admits an address that begins "))) (EApp (EVar "$core.display") (EVar "longer"))) (ELit (LString "; end the pattern at a `:`, or grant the exact addresses"))))))
(DTypeSig false "userinfoRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "userinfoRemark" ((PVar "pattern")) (EBlock (DoLet false false (PVar "other") (EApp (EVar "tomlQuoted") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "pattern")) (ELit (LInt 1)))) (EVar "pattern")))) (ELit (LString "@other.net"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Net` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "pattern")))) (ELit (LString " is a text prefix, and also admits a URL such as "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ", whose host is `other.net`; end the pattern after the `/` that follows the host"))))))
(DTypeSig false "hostRemark" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "hostRemark" ((PVar "pattern")) (EBlock (DoLet false false (PVar "stem") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "pattern")) (ELit (LInt 1)))) (EVar "pattern"))) (DoLet false false (PVar "dot") (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "."))) (EVar "stem")) (ELit (LString "")) (ELit (LString ".")))) (DoLet false false (PVar "other") (EApp (EVar "tomlQuoted") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dot"))) (ELit (LString "other.net"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`Net` ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EVar "pattern")))) (ELit (LString " is a text prefix, and also admits a host such as "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "; grant the exact host names"))))))
