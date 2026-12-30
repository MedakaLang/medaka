# META
source_lines=868
stages=DESUGAR,MARK
# SOURCE
{- regions_cmd.mdk: `medaka regions <file.mdk> [-- <argument>...]`, the verb
   that chooses a program's region sites from runs of the program and writes
   them as the placement `medaka build` reads (driver/region_placement.mdk).

   The program is built twice, as `medaka build` makes it with no site and
   with every function a region site, and run several times with the
   arguments given, each time with an empty standard input.  The first run is
   of the build with no site, for the most the program's heap holds: a site
   holds its function's frame, so the other build keeps alive what a loop
   through a function value had let go, and its heap is no measure of the
   program.  The others are of the build with every function a site:

   1. a census (`MEDAKA_REGIONS_CENSUS=1`, runtime/medaka_rt.c): each
      function's calls, the bytes the collector handed out inside them, the
      most one call took, and whether the function was entered again inside a
      call of itself.  The eligible functions are those no call of which took
      over the budget, whose calls take the floor or more on average, and
      that were not entered again: a region there holds a bounded amount, and
      its function is on no loop the build could not see.
   2. the eligible functions' regions opened (`MEDAKA_REGIONS=1`): the bytes
      each function's calls put in arenas, the regions inside them counted
      with its own, and the bytes its regions copied out at their exits.  The
      candidates are the eligible functions whose regions held the floor or
      more each, held the share or more of the program's bytes together, and
      copied out the survival share or less of what they held.  The collector's
      count of step 1 does not say this: a cell that holds no pointer (a
      String, a Float, the bytes of a file) and a cell the runtime builds for
      itself are the collector's with a region open, and a region frees
      neither.  At most 16 regions are open at one time, so a call under 16
      others opens none: a function with such a call is measured in a further
      run, with the functions not yet measured listed alone (`measuredExits`).
   3. a census with the candidates listed: the bytes each takes inside no
      call of another candidate.  The chosen sites are the candidates with the
      share or more of the program's allocation there, so a function whose
      cells a caller's region would hold already is left out.
   4. the chosen sites' regions opened: what each site's own arenas held and
      copied out with the others open.  A site whose regions there fall short
      of step 2's limits is no candidate after all, and steps 3 and 4 are made
      again without it, so that a function it had covered is chosen in its
      place (`settledSites`).  Of several that fall short, the ones inside
      another of them go first: the outer one may have fallen short only
      because their regions took its cells, and is judged again without them
      (`innerShort`).  The placement is the sites of the round that drops
      none, and what the verb prints and the file records is that round's.

   A run names its own process (`MEDAKA_REGIONS_PROCESS`), so a program the
   profiled one starts opens and counts nothing: the profile is of the one
   program.

   A placement holds for runs like the profiled ones.  The budget bounds what
   one region held in those runs and in no other: a region frees nothing
   before its function returns, so a run whose calls allocate more holds
   more.  And a site holds its function's frame until the call returns,
   regions on or off: a function that a loop enters again through a function
   value or a method, which step 1 leaves out when the runs show it, grows the
   stack by a frame a turn when it is a site. -}

import args.{
  ArgSpec, Args, Trailing(..), flagInt, intValue, lastValue, spec, switch,
  value, withStrictDash, withTrailing
}
import driver.scratch_dir.{cleanupTempDir, makeTempDir}
import driver.region_placement.{
  PlacedSite(..), Placement(..), functionNamed, placementPathFor,
  renderPlacement, symbolNamed
}
import int.{parse as parseInt}
import list.{filterMap, head, partition, reverse, sortBy, take, takeEnd}
import string.{
  byteLength, contains, join, padLeft, splitLines, splitOnce, stripPrefix, trim
}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omLookup
}

export
regionsHelpText : String
regionsHelpText = stringConcat [
  "medaka regions — Choose a program's region sites from runs of the program\n\n",
  "Usage:\n  medaka regions <file.mdk> [-o <placement>] [--budget <bytes>] [--allow-internal] [-- <argument>...]\n\n",
  "  <file.mdk>         the program's entry\n",
  "  -- <argument>...   the arguments the program is run with\n",
  "  -o <placement>     where the placement is written (default: <file.mdk> with\n",
  "                     `.regions.toml` in place of `.mdk`, where `medaka build` reads it)\n",
  "  --budget <bytes>   the most a call of a function may allocate for the function\n",
  "                     to be a site (default: an eighth of the most the program's\n",
  "                     heap held, and 1 MiB or more)\n",
  "  --allow-internal   permit internal-only externs outside stdlib/\n\n",
  "Builds the program with every function counted, runs it several times with the\n",
  "arguments given and an empty standard input, and writes the functions whose calls\n",
  "allocate much and keep little: a region at one frees what the call allocated when\n",
  "the call returns, and the collector never looks at it. `medaka build` makes those\n",
  "functions region sites. A region opens at a site when the built program runs under\n",
  "MEDAKA_REGIONS=1. Without it a site costs a call and a test, and holds its\n",
  "function's stack frame until the call returns.\n\n",
  "A function entered again inside a call of itself is never placed: a loop that\n",
  "runs through a function value would hold a frame for each turn at such a site.\n",
  "The placement is as good as the runs: give arguments that make the program do its\n",
  "ordinary work, and profile again when that work has changed.\n",
]

export
regionsArgSpec : ArgSpec
regionsArgSpec =
  withTrailing
    TrailingAfterSeparator
    (withStrictDash
      (spec "regions" [
        switch
          ["--allow-internal"]
          "permit internal-only externs outside stdlib/",
        value ["-o"] "PATH" "where the placement is written",
        intValue
          ["--budget"]
          "BYTES"
          "the most a call of a function may allocate for it to be a site",
      ]))

-- The two builds of a profile: the program with no region site, and with
-- every function one.
public export data ProfileBuild = WithoutSites | EveryFunction

-- A site's line of a census: its calls that were inside no other call of it,
-- the bytes the collector handed out in those calls, the most one of them
-- took, the bytes of those that were inside no call of another listed site,
-- and the most of its calls open at one time.
public export data CensusRow = CensusRow {
  crSite : String,
  crCalls : Int,
  crBytes : Int,
  crLargest : Int,
  crOutermost : Int,
  crDeepest : Int,
} deriving (Eq, Debug)

-- A site's line of a run with regions: the regions it opened, the bytes
-- their arenas handed out, the bytes their exits copied out, the bytes its
-- calls put in arenas with the regions inside them counted, which is what its
-- arenas would have handed out with no other site open, and its calls that
-- opened no region, whose bytes the others lack.
public export data SiteExit = SiteExit {
  seRegions : Int,
  seArena : Int,
  seCopied : Int,
  seAlone : Int,
  seSkipped : Int,
} deriving (Eq, Debug)

-- The limits a placement is chosen under.
public export data Limits = Limits {
  -- the most a call may allocate, in bytes
  lmBudget : Int,
  -- the fewest bytes a call allocates, and a region holds, on average
  lmFloor : Int,
  -- the most a site's regions copy out, in thousandths of what they held
  lmSurvival : Int,
  -- the least a site's regions hold, and the least it allocates outside
  -- every other, in thousandths of what the program allocated
  lmShare : Int,
}

-- The limits of a program whose heap held [heap] bytes at most.  The regions open
-- at one time hold what the call of the outermost has allocated and the
-- copies the inner ones left in it, and the budget bounds the first in the
-- profiled runs: an eighth of [heap] keeps one call from holding a share of
-- the program's memory that the collector would have freed inside it.  A call
-- that allocates under a kibibyte frees less than its region's entry and exit
-- cost.
export
limitsFor : Int -> Limits
limitsFor heap = Limits {
  lmBudget = max (heap / 8) (1024 * 1024),
  lmFloor = 1024,
  lmSurvival = 200,
  lmShare = 5,
}

number : String -> Int
number text = optionOr 0 (parseInt (trim text))

-- `regions-census <site>: calls N, bytes B (largest L), outermost T, deepest
-- D`.  A site with a number for its name is one a program placed by hand
-- (support/region.mdk), and one named by a symbol is of no function of the
-- source: a placement names neither.
censusRow : String -> Option CensusRow
censusRow line = do
  body <- stripPrefix "regions-census " line
  (site, counts) <- splitOnce ": calls " body
  (calls, afterCalls) <- splitOnce ", bytes " counts
  (bytes, afterBytes) <- splitOnce " (largest " afterCalls
  (largest, afterLargest) <- splitOnce "), outermost " afterBytes
  (outermost, deepest) <- splitOnce ", deepest " afterLargest
  if isSome (parseInt site) || symbolNamed site then
    None
  else
    Some CensusRow {
      crSite = site,
      crCalls = number calls,
      crBytes = number bytes,
      crLargest = number largest,
      crOutermost = number outermost,
      crDeepest = number deepest,
    }

-- The sites of the census [report], in its order.  A report is one
-- program's (`profileRun`), so a site has one line.
export
censusRows : String -> List CensusRow
censusRows report = filterMap censusRow (splitLines report)

-- `regions-program: allocated N, heap H`: the bytes the program allocated
-- and the most its collector's heap held; `None` when [report] has no such
-- line.
export
programCounts : String -> Option (Int, Int)
programCounts report =
  let line text = do
    body <- stripPrefix "regions-program: allocated " text
    (allocated, heap) <- splitOnce ", heap " body
    Some (number allocated, number heap)
  head (filterMap line (splitLines report))

-- `regions-site <site>: regions N, arena bytes A (largest L), copied out C,
-- close T s, alone I, skipped K`: each site's line of a run with regions.
export
siteExits : String -> OrdMap SiteExit
siteExits report =
  let line text = do
    body <- stripPrefix "regions-site " text
    (site, counts) <- splitOnce ": regions " body
    (regions, afterRegions) <- splitOnce ", arena bytes " counts
    (arena, afterArena) <- splitOnce " (largest " afterRegions
    (_, afterLargest) <- splitOnce "), copied out " afterArena
    (copied, afterCopied) <- splitOnce ", close " afterLargest
    (_, afterClose) <- splitOnce " s, alone " afterCopied
    (alone, skipped) <- splitOnce ", skipped " afterClose
    Some (
      site,
      SiteExit {
        seRegions = number regions,
        seArena = number arena,
        seCopied = number copied,
        seAlone = number alone,
        seSkipped = number skipped,
      },
    )
  fold
    (acc (site, (e : SiteExit)) => omInsert site e acc)
    omEmpty
    (filterMap line (splitLines report))

-- No call of the site allocated over the budget, and a call allocates the
-- floor or more on average.
allocatesWithin : Limits -> CensusRow -> Bool
allocatesWithin limits r =
  r.crCalls > 0
    && r.crLargest <= limits.lmBudget
    && r.crBytes / r.crCalls >= limits.lmFloor

-- The sites of [rows] a region may be tried at: those that allocate within
-- the limits and were never entered again inside a call of themselves.
export
eligibleSites : Limits -> List CensusRow -> List CensusRow
eligibleSites limits rows =
  filter ((r : CensusRow) => allocatesWithin limits r && r.crDeepest <= 1) rows

-- The sites of [rows] that allocate within the limits and are left out for
-- having been entered again inside a call of themselves.
export
reenteredSites : Limits -> List CensusRow -> List CensusRow
reenteredSites limits rows =
  filter ((r : CensusRow) => allocatesWithin limits r && r.crDeepest > 1) rows

-- The thousandths of what a site's regions held that their exits copied out,
-- for a site whose regions held the floor or more each and the share or more
-- of the program's [allocated] bytes together; `None` for any other, where a
-- region frees too little to open.
export
copiedShare : Limits -> Int -> SiteExit -> Option Int
copiedShare limits allocated e =
  if e.seRegions > 0
    && e.seAlone / e.seRegions >= limits.lmFloor
    && e.seAlone * 1000 >= allocated * limits.lmShare then
    Some (e.seCopied * 1000 / max e.seAlone 1)
  else
    None

-- The sites of [rows] whose regions held enough and copied out the survival
-- share or less of it, by the counts [exits] of a run with regions at all of
-- them.
export
candidateSites : Limits ->
  Int ->
  OrdMap SiteExit ->
  List CensusRow ->
  List CensusRow
candidateSites limits allocated exits rows =
  filter
    ((r : CensusRow) => match omLookup r.crSite exits
      Some e => match copiedShare limits allocated e
        Some share => share <= limits.lmSurvival
        None => False
      None => False)
    rows

-- The placement's sites: of the sites [candidates] names, those that in the
-- census [rows], taken with the candidates listed, allocated the share or
-- more of the [allocated] bytes of the program outside every other; the one
-- that allocated most first.
export
chosenSites : Limits -> Int -> OrdMap Unit -> List CensusRow -> List CensusRow
chosenSites limits allocated candidates rows =
  reverse
    (sortBy
      ((a : CensusRow) (b : CensusRow) => compare a.crOutermost b.crOutermost)
      (filter
        ((r : CensusRow) =>
          omHasKey r.crSite candidates
            && r.crOutermost > 0
            && r.crOutermost * 1000 >= allocated * limits.lmShare)
        rows))

-- The sites of [chosen] to keep, by the counts [exits] of a run with regions
-- at all of them: those whose own regions held the floor or more each and the
-- share or more of the program's [allocated] bytes together, and copied out
-- the survival share or less of what they held.
export
keptSites : Limits -> Int -> OrdMap SiteExit -> List CensusRow -> List CensusRow
keptSites limits allocated exits chosen =
  filter
    ((r : CensusRow) => match omLookup r.crSite exits
      Some e =>
        e.seRegions > 0
          && e.seArena / e.seRegions >= limits.lmFloor
          && e.seArena * 1000 >= allocated * limits.lmShare
          && e.seCopied * 1000 <= limits.lmSurvival * e.seArena
      None => False)
    chosen

-- The chosen site [r] as the placement records it, with what its regions
-- held and copied out by [exits], the counts of a run with regions at the
-- placement's sites.
export
placedSite : OrdMap SiteExit -> CensusRow -> PlacedSite
placedSite exits r =
  let (held, copied) = match omLookup r.crSite exits
    Some e => (e.seArena, e.seCopied)
    None => (0, 0)
  PlacedSite {
    psFunction = r.crSite,
    psCalls = r.crCalls,
    psLargest = r.crLargest,
    psHeld = held,
    psCopied = copied,
  }

-- The bytes of a site's name that a run's report holds at most
-- (runtime/medaka_rt.c, the `label` of `mdk_rgn_report`).  A name of that
-- length was cut there and is no site's.
nameBytes : Int
nameBytes = 511

-- The most bytes of names a run is handed in `MEDAKA_REGIONS_SITES`: a system
-- holds one variable to 128 KiB (Linux, `MAX_ARG_STRLEN`).
namesLimit : Int
namesLimit = 120000

-- The rows of [rows] that allocated most, as many as have names of [limit]
-- bytes together.
export
sitesWithin : Int -> List CensusRow -> List CensusRow
sitesWithin limit rows =
  let largestFirst =
    reverse
      (sortBy
        ((a : CensusRow) (b : CensusRow) => compare a.crBytes b.crBytes)
        rows)
  let step =
    (used, kept) (r : CensusRow) =>
      let size = byteLength r.crSite + 1
      if used + size <= limit then (used + size, r :: kept) else (limit, kept)
  reverse (snd (fold step (0, []) largestFirst))

namesOf : List CensusRow -> List String
namesOf rows = map ((r : CensusRow) => r.crSite) rows

siteNames : List CensusRow -> String
siteNames rows = join "," (namesOf rows)

-- The variables of the region mode, which a run is started without so that
-- it has the ones the profile gives it and no other.
modeVariables : List String
modeVariables = [
  "MEDAKA_REGIONS",
  "MEDAKA_REGIONS_CENSUS",
  "MEDAKA_REGIONS_SITES",
  "MEDAKA_REGIONS_EVERY",
  "MEDAKA_REGIONS_VERIFY",
  "MEDAKA_REGIONS_BREAK",
  "MEDAKA_REGIONS_STATS",
  "MEDAKA_REGIONS_STATS_FILE",
  "MEDAKA_REGIONS_PROCESS",
]

-- One run of [command] under the assignments [mode], with an empty standard
-- input: the report it wrote to [report], empty when it wrote none.  `env`
-- reads a word with `=` in it as an assignment wherever it stands before the
-- command, so the command is handed to a second `sh`, whose name has none.
-- Each step is an `exec`, so the first shell's `$$` is the program's own
-- process, which `MEDAKA_REGIONS_PROCESS` names: a program it starts has the
-- variables and another number, and reads none of them.
-- [killed] is what is said after a run a signal ended.
profileRun : String ->
  List String ->
  List String ->
  String ->
  List String ->
  <IO> Result String String
profileRun what killed mode report command =
  let unset = join " " (map ("-u " ++ _) modeVariables)
  let started =
    "exec env \{unset} \"MEDAKA_REGIONS_PROCESS=$$\" \"$@\" < /dev/null"
  let words =
    mode
      ++ ["MEDAKA_REGIONS_STATS_FILE=\{report}"]
      ++ ["sh", "-c", "exec \"$0\" \"$@\""]
      ++ command
  match runCommand "sh" (["-c", started, "sh"] ++ words)
    Err why => Err "the program could not be run for \{what}: \{why}"
    Ok (0, _, _) => Ok (resultOr "" (readFile report))
    Ok (code, _, err) =>
      -- A status over 128 is a signal's: the stack or the memory ran out.
      let cause = if code > 128 then killed else []
      Err
        (join
          "\n"
          ("the program's run for \{what} ended with status \{intToString code}; its last lines on standard error:"
            :: map ("  " ++ _) (takeEnd 12 (splitLines (trim err))) ++ cause))

-- What a profile found, for the lines the verb prints.
data Profile = Profile {
  pfPlacement : Placement,
  pfCalled : Int,
  pfEligible : Int,
  pfCandidates : Int,
  -- the functions left out for having been entered again inside themselves
  pfReentered : List String,
  -- the eligible functions no run measured whole
  pfUnmeasured : List String,
  -- the functions a region could be tried at but for a name no placement holds
  pfUnnamed : List String,
  -- the eligible functions no region of which closed in the run
  pfUnclosed : List String,
  -- the functions that fell short in the last run, when `settleRounds` ended
  -- the rounds
  pfShort : List String,
  -- the regions the placement's run opened
  pfRegions : Int,
  -- the bytes the last census allocated
  pfAllocatedAgain : Int,
}

-- What is said of a run of the build with every function a site that a signal
-- ended.
framesHeld : List String
framesHeld = [
  "This run is of the program built with every function a region site, where each function holds its stack frame until it returns: a program that loops through a function value or a method can run out of stack here and not when it is built plainly.",
]

-- The run of the program [plain], built with no site, and the runs of
-- [binary], built with every function one, with [arguments].
profileOf : Option Int ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  <IO> Result String Profile
profileOf budget dir input plain binary arguments = do
  let command = binary :: arguments
  let census = "MEDAKA_REGIONS_CENSUS=1"
  let counted what = profileRun what framesHeld
  let listed what file rows =
    counted
      what
      [census, "MEDAKA_REGIONS_SITES=\{siteNames rows}"]
      "\{dir}/\{file}"
      command
  let opened what file rows = do
    report <- counted
      what
      ["MEDAKA_REGIONS=1", "MEDAKA_REGIONS_SITES=\{siteNames rows}"]
      "\{dir}/\{file}"
      command
    if contains "regions: opened " report then
      Ok report
    else
      Err
        "the program opened no region under MEDAKA_REGIONS=1: it is linked with a collector that offers none (runtime/medaka_rt.c, \"regions\"), so there is nothing to place"
  alone <- profileRun "its size" [] [census] "\{dir}/size" (plain :: arguments)
  let unreported what =
    "the program's run for \{what} wrote no report under MEDAKA_REGIONS_CENSUS=1 (runtime/medaka_rt.c, \"regions\")"
  heap <- match programCounts alone
    Some (_, size) => Ok size
    None => Err (unreported "its size")
  first <- counted "the census" [census] "\{dir}/census" command
  allocated <- match programCounts first
    Some (bytes, _) => Ok bytes
    None => Err (unreported "the census")
  let asked = limitsFor heap
  let limits = { asked | lmBudget = optionOr asked.lmBudget budget }
  let rows = censusRows first
  -- A name with a comma is two in the list a run is handed, the file's
  -- reader takes none `functionNamed` refuses, and a report cuts a name at
  -- `nameBytes`.
  let (named, unnamed) =
    partition
      ((r : CensusRow) =>
        functionNamed r.crSite && byteLength r.crSite < nameBytes)
      (eligibleSites limits rows)
  let eligible = sitesWithin namesLimit named
  measured <- measuredExits
    (round => opened "the regions" "regions\{intToString round}")
    eligible
  let candidates = candidateSites limits allocated measured.meExits eligible
  settled <- settledSites
    (round => listed "the second census" "listed\{intToString round}")
    (round level =>
      listed
        "the census of the functions that fell short"
        "short\{intToString round}.\{intToString level}")
    (round => opened "the placement" "placed\{intToString round}")
    limits
    allocated
    candidates
  let sites =
    reverse
      (sortBy
        ((a : PlacedSite) (b : PlacedSite) => compare a.psHeld b.psHeld)
        (map (placedSite settled.stExits) settled.stSites))
  Ok Profile {
    pfPlacement = Placement {
      plProgram = input,
      plArguments = arguments,
      plAllocated = allocated,
      plHeap = heap,
      plBudget = limits.lmBudget,
      plFloor = limits.lmFloor,
      plSurvival = limits.lmSurvival,
      plShare = limits.lmShare,
      plSites = sites,
    },
    pfCalled = length rows,
    pfEligible = length eligible + length unnamed,
    pfCandidates = length candidates,
    pfReentered = namesOf (reenteredSites limits rows),
    pfUnmeasured = namesOf measured.meSkipped,
    pfUnnamed = namesOf unnamed,
    pfUnclosed = namesOf measured.meUnclosed,
    pfShort = namesOf settled.stShort,
    pfRegions =
      fold
        (sum (r : CensusRow) => match omLookup r.crSite settled.stExits
          Some e => sum + e.seRegions
          None => sum)
        0
        settled.stSites,
    pfAllocatedAgain = optionOr allocated settled.stAllocated,
  }

-- The most runs `measuredExits` makes.
measureRounds : Int
measureRounds = 8

-- What `measuredExits` found: what regions at each site hold and copy out;
-- the sites with a call no run opened a region for; and the sites with no
-- line in the run that listed them, which closed no region there.
data Measured = Measured {
  meExits : OrdMap SiteExit,
  meSkipped : List CensusRow,
  meUnclosed : List CensusRow,
}

-- What regions at each of [eligible] hold and copy out.  [opened] makes the
-- run of a round with regions at the sites it is given and answers with its
-- report.  The first round lists every site.  At most 16 regions are open at
-- one time (runtime/medaka_rt.c, `MDK_RGN_MAX_DEPTH`), so a call under 16
-- open regions opens none and its site's counts lack it: such a site is
-- listed again in the next round with the others like it, where fewer
-- regions are open around its calls.  A site's bytes with the regions inside
-- it counted, and what its regions copy out, are the same whichever other
-- sites are listed.  The rounds end when a round measures no site more, and
-- after `measureRounds` of them.  A region is counted when it closes, so a
-- site whose every call the program ended inside has no line, as one the run
-- did not call has none.
measuredExits : (Int -> List CensusRow -> <IO> Result String String) ->
  List CensusRow ->
  <IO> Result String Measured
measuredExits opened eligible =
  let measure round sites known unclosed =
    if isEmpty sites then
      Ok Measured { meExits = known, meSkipped = [], meUnclosed = unclosed }
    else do
      report <- opened round sites
      let exits = siteExits report
      let lacking =
        (r : CensusRow) => match omLookup r.crSite exits
          Some e => e.seSkipped > 0
          None => False
      let left = filter lacking sites
      let silent =
        filter ((r : CensusRow) => not (omHasKey r.crSite exits)) sites
      let known2 =
        fold
          (acc (r : CensusRow) => match omLookup r.crSite exits
            Some e if e.seSkipped == 0 => omInsert r.crSite e acc
            _ => acc)
          known
          sites
      let unclosed2 = unclosed ++ silent
      if isEmpty left
        || length left == length sites
        || round >= measureRounds then
        Ok Measured {
          meExits = known2,
          meSkipped = left,
          meUnclosed = unclosed2,
        }
      else
        measure (round + 1) left known2 unclosed2
  measure 1 eligible omEmpty []

-- The most rounds `settledSites` makes.
settleRounds : Int
settleRounds = 8

-- What `settledSites` found: the placement's sites as their last census
-- counted them, the counts of the run with regions at them, the bytes that
-- census allocated, `None` when no census was taken, and the sites that fell
-- short in that run when `settleRounds` ended the rounds: the run had regions
-- at those too.
data Settled = Settled {
  stSites : List CensusRow,
  stExits : OrdMap SiteExit,
  stAllocated : Option Int,
  stShort : List CensusRow,
}

-- The sites of [short], which fell short in one run, to drop first.
-- [inside] takes the census of a level with the sites it is given listed,
-- which says of each whether some of its calls were inside a call of another
-- of them.  When none was, or all were, the sites go together.  Otherwise
-- the ones with such calls are looked at again among themselves, a level
-- down, to the innermost.  A site that falls short around another that does
-- may do so only because the inner one's regions took its cells, so it is
-- judged again without the inner one.
innerShort : (Int -> List CensusRow -> <IO> Result String String) ->
  Int ->
  List CensusRow ->
  <IO> Result String (List CensusRow)
innerShort _ _ [one] = Ok [one]
innerShort inside level short = do
  census <- inside level short
  let within =
    omFromNames
      (namesOf
        (filter
          ((r : CensusRow) => r.crOutermost < r.crBytes)
          (censusRows census)))
      omEmpty
  let inner = filter ((r : CensusRow) => omHasKey r.crSite within) short
  if isEmpty inner || length inner == length short then
    Ok short
  else
    innerShort inside (level + 1) inner

-- The placement's sites of the [candidates].  [listed] makes a round's census
-- with the sites it is given listed, [inside] a census of sites that fell
-- short in the round, one a level of `innerShort`, and [opened] the round's
-- run with regions at the sites it is given; each answers with its report.
-- A round chooses among
-- the candidates left (`chosenSites`) and opens regions at the chosen.  A
-- chosen site whose regions there fall short (`keptSites`) is no candidate
-- in the next round, so a function its calls had covered can be chosen in
-- its place; of several, `innerShort` says which go first.  The sites are
-- those of the round that drops none, or of round `settleRounds` without the
-- ones that fell short in it.
settledSites : (Int -> List CensusRow -> <IO> Result String String) ->
  (Int -> Int -> List CensusRow -> <IO> Result String String) ->
  (Int -> List CensusRow -> <IO> Result String String) ->
  Limits ->
  Int ->
  List CensusRow ->
  <IO> Result String Settled
settledSites listed inside opened limits allocated candidates =
  let named rows = omFromNames (namesOf rows) omEmpty
  let without names rows =
    filter ((r : CensusRow) => not (omHasKey r.crSite names)) rows
  let none counted = Settled {
    stSites = [],
    stExits = omEmpty,
    stAllocated = counted,
    stShort = [],
  }
  let settle round pool again =
    if isEmpty pool then
      Ok (none again)
    else do
      census <- listed round pool
      let counted = map fst (programCounts census)
      let chosen = chosenSites limits allocated (named pool) (censusRows census)
      if isEmpty chosen then
        Ok (none counted)
      else do
        report <- opened round chosen
        let exits = siteExits report
        let kept = keptSites limits allocated exits chosen
        let short = without (named kept) chosen
        if isEmpty short || round >= settleRounds then
          Ok Settled {
            stSites = kept,
            stExits = exits,
            stAllocated = counted,
            stShort = short,
          }
        else do
          dropped <- innerShort (inside round) 1 short
          settle (round + 1) (without (named dropped) pool) counted
  settle 1 candidates None

-- The lines the verb prints of [found], whose placement went to [path].
export
profileLines : Profile -> String -> List String
profileLines found path =
  let p = found.pfPlacement
  let n = intToString
  let column width text = padLeft width ' ' text
  let siteLine =
    (s : PlacedSite) =>
      "\{column 14 (n s.psHeld)}\{column 12 (n s.psCopied)}\{column 10 (n s.psCalls)}\{column 14 (n s.psLargest)}  \{s.psFunction}"
  let total field = fold (sum (s : PlacedSite) => sum + field s) 0 p.plSites
  let held = total ((s : PlacedSite) => s.psHeld)
  let copied = total ((s : PlacedSite) => s.psCopied)
  let program =
    "\{p.plProgram}: \{n p.plAllocated} bytes allocated, in a heap that held \{n p.plHeap} at most"
  let functions =
    "functions called: \{n found.pfCalled}; with calls of \{n p.plFloor} bytes or more on average and never over \{n p.plBudget}: \{n found.pfEligible}; of those, with regions that held \{n p.plFloor} bytes or more each and \{n p.plShare} thousandths of the program's bytes or more together, and copied out \{n p.plSurvival} thousandths or less: \{n found.pfCandidates}; placed, as the ones that still do with the others open: \{n (length p.plSites)}"
  let heading =
    "\{column 14 "held"}\{column 12 "copied"}\{column 10 "calls"}\{column 14 "largest call"}  function"
  let measured =
    "with regions at these the program opened \{n found.pfRegions} regions, which held \{n held} of the \{n p.plAllocated} bytes it allocated (\{n (held * 1000 / max p.plAllocated 1)} thousandths) and copied \{n copied} out"
  let legend =
    "held, copied: the bytes in the arenas of the function's regions, and those copied out when they closed; largest call: the most the collector handed one call"
  let table =
    if isEmpty p.plSites then
      [
        "no function is placed: none of those measured has regions that hold \{n p.plShare} thousandths of the program's bytes and copy out \{n p.plSurvival} thousandths or less of them",
      ]
    else
      heading :: map siteLine p.plSites ++ [measured, legend]
  let reentered =
    leftOut "entered again inside a call of themselves" found.pfReentered
  let unmeasured =
    leftOut
      "not measured, since 16 regions were open around some of their calls in each run that listed them"
      found.pfUnmeasured
  let unnamed =
    leftOut
      "with a name no placement holds (a comma, a `*`, a tab, a space at an end, or \{n nameBytes} bytes or more)"
      found.pfUnnamed
  let unclosed =
    leftOut
      "with no region closed in the run: the program ended inside their calls, or did not call them there"
      found.pfUnclosed
  let unsettled =
    if isEmpty found.pfShort then
      []
    else
      [
        "note: the choice did not settle in \{n settleRounds} rounds: the figures above are of a run that also had regions at these, which fell short there, and no function their calls cover was tried: \{firstFive found.pfShort}",
      ]
  let drift =
    if differs p.plAllocated found.pfAllocatedAgain then
      [
        "note: the runs differ: one allocated \{n p.plAllocated} bytes and another \{n found.pfAllocatedAgain}; the placement is of runs that do the same work",
      ]
    else
      []
  program
    :: functions
    :: table
      ++ reentered
      ++ unnamed
      ++ unmeasured
      ++ unclosed
      ++ unsettled
      ++ drift
      ++ ["wrote \{path}"]

-- The first five of [names], and how many more there are.
firstFive : List String -> String
firstFive names =
  let more =
    if length names > 5 then
      " and \{intToString (length names - 5)} more"
    else
      ""
  "\{join ", " (take 5 names)}\{more}"

-- The line that names the functions [names] left out because of [why].
leftOut : String -> List String -> List String
leftOut _ [] = []
leftOut why names = ["left out, \{why}: \{firstFive names}"]

-- Two runs' bytes are a twentieth or more apart.
differs : Int -> Int -> Bool
differs a b =
  let gap = if a > b then a - b else b - a
  gap * 20 > max a b

-- `medaka regions`: [build] makes the build it is asked for of the entry it
-- is given, at the path it is given, and answers why not.  The exit code.
export
runRegions : (ProfileBuild -> String -> String -> <IO> Result String Unit) ->
  Args ->
  <IO> Int
runRegions build a = match a.positionals
  [input] => match makeTempDir ()
    Err why => refused "could not create a scratch directory: \{why}"
    Ok dir =>
      let code = profileIn build a dir input
      cleanupTempDir dir
      code
  _ =>
    ePutStrLn
      "usage: medaka regions <file.mdk> [-o <placement>] [--budget <bytes>] [--allow-internal] [-- <argument>...]"
    1

refused : String -> <IO> Int
refused why =
  ePutStrLn "medaka regions: \{why}"
  1

profileIn : (ProfileBuild -> String -> String -> <IO> Result String Unit) ->
  Args ->
  String ->
  String ->
  <IO> Int
profileIn build a dir input =
  let plain = "\{dir}/plain"
  let binary = "\{dir}/profile"
  let path = optionOrElse (_ => placementPathFor input) (lastValue "-o" a)
  let built = do
    _ <- build WithoutSites input plain
    build EveryFunction input binary
  match flagInt "--budget" a
    Some bytes if bytes < 1 => refused "--budget: a number of bytes, 1 or more"
    budget => match built
      Err why =>
        ePutStrLn why
        1
      Ok () => match profileOf budget dir input plain binary a.rest
        Err why => refused why
        Ok found => match writeFile path (renderPlacement found.pfPlacement)
          Err why => refused "\{path}: \{why}"
          Ok () =>
            println (join "\n" (profileLines found path))
            0
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "Trailing" true) (mem "flagInt" false) (mem "intValue" false) (mem "lastValue" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false) (mem "withTrailing" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "cleanupTempDir" false) (mem "makeTempDir" false))))
(DUse false (UseGroup ("driver" "region_placement") ((mem "PlacedSite" true) (mem "Placement" true) (mem "functionNamed" false) (mem "placementPathFor" false) (mem "renderPlacement" false) (mem "symbolNamed" false))))
(DUse false (UseGroup ("int") ((mem "parse" false "parseInt"))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "head" false) (mem "partition" false) (mem "reverse" false) (mem "sortBy" false) (mem "take" false) (mem "takeEnd" false))))
(DUse false (UseGroup ("string") ((mem "byteLength" false) (mem "contains" false) (mem "join" false) (mem "padLeft" false) (mem "splitLines" false) (mem "splitOnce" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DTypeSig true "regionsHelpText" (TyCon "String"))
(DFunDef false "regionsHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka regions — Choose a program's region sites from runs of the program\n\n")) (ELit (LString "Usage:\n  medaka regions <file.mdk> [-o <placement>] [--budget <bytes>] [--allow-internal] [-- <argument>...]\n\n")) (ELit (LString "  <file.mdk>         the program's entry\n")) (ELit (LString "  -- <argument>...   the arguments the program is run with\n")) (ELit (LString "  -o <placement>     where the placement is written (default: <file.mdk> with\n")) (ELit (LString "                     `.regions.toml` in place of `.mdk`, where `medaka build` reads it)\n")) (ELit (LString "  --budget <bytes>   the most a call of a function may allocate for the function\n")) (ELit (LString "                     to be a site (default: an eighth of the most the program's\n")) (ELit (LString "                     heap held, and 1 MiB or more)\n")) (ELit (LString "  --allow-internal   permit internal-only externs outside stdlib/\n\n")) (ELit (LString "Builds the program with every function counted, runs it several times with the\n")) (ELit (LString "arguments given and an empty standard input, and writes the functions whose calls\n")) (ELit (LString "allocate much and keep little: a region at one frees what the call allocated when\n")) (ELit (LString "the call returns, and the collector never looks at it. `medaka build` makes those\n")) (ELit (LString "functions region sites. A region opens at a site when the built program runs under\n")) (ELit (LString "MEDAKA_REGIONS=1. Without it a site costs a call and a test, and holds its\n")) (ELit (LString "function's stack frame until the call returns.\n\n")) (ELit (LString "A function entered again inside a call of itself is never placed: a loop that\n")) (ELit (LString "runs through a function value would hold a frame for each turn at such a site.\n")) (ELit (LString "The placement is as good as the runs: give arguments that make the program do its\n")) (ELit (LString "ordinary work, and profile again when that work has changed.\n")))))
(DTypeSig true "regionsArgSpec" (TyCon "ArgSpec"))
(DFunDef false "regionsArgSpec" () (EApp (EApp (EVar "withTrailing") (EVar "TrailingAfterSeparator")) (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "regions"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "where the placement is written"))) (EApp (EApp (EApp (EVar "intValue") (EListLit (ELit (LString "--budget")))) (ELit (LString "BYTES"))) (ELit (LString "the most a call of a function may allocate for it to be a site"))))))))
(DData Public "ProfileBuild" () ((variant "WithoutSites" (ConPos)) (variant "EveryFunction" (ConPos))) ())
(DData Public "CensusRow" () ((variant "CensusRow" (ConNamed (field "crSite" (TyCon "String")) (field "crCalls" (TyCon "Int")) (field "crBytes" (TyCon "Int")) (field "crLargest" (TyCon "Int")) (field "crOutermost" (TyCon "Int")) (field "crDeepest" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "CensusRow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "CensusRow" ((rf "crSite" (PVar "$der$a0")) (rf "crCalls" (PVar "$der$a1")) (rf "crBytes" (PVar "$der$a2")) (rf "crLargest" (PVar "$der$a3")) (rf "crOutermost" (PVar "$der$a4")) (rf "crDeepest" (PVar "$der$a5"))) false) (PRec "CensusRow" ((rf "crSite" (PVar "$der$b0")) (rf "crCalls" (PVar "$der$b1")) (rf "crBytes" (PVar "$der$b2")) (rf "crLargest" (PVar "$der$b3")) (rf "crOutermost" (PVar "$der$b4")) (rf "crDeepest" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "CensusRow")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "CensusRow" ((rf "crSite" (PVar "$der$a0")) (rf "crCalls" (PVar "$der$a1")) (rf "crBytes" (PVar "$der$a2")) (rf "crLargest" (PVar "$der$a3")) (rf "crOutermost" (PVar "$der$a4")) (rf "crDeepest" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CensusRow {")) (ELit (LString " crSite = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", crCalls = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", crBytes = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", crLargest = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", crOutermost = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", crDeepest = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "SiteExit" () ((variant "SiteExit" (ConNamed (field "seRegions" (TyCon "Int")) (field "seArena" (TyCon "Int")) (field "seCopied" (TyCon "Int")) (field "seAlone" (TyCon "Int")) (field "seSkipped" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "SiteExit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SiteExit" ((rf "seRegions" (PVar "$der$a0")) (rf "seArena" (PVar "$der$a1")) (rf "seCopied" (PVar "$der$a2")) (rf "seAlone" (PVar "$der$a3")) (rf "seSkipped" (PVar "$der$a4"))) false) (PRec "SiteExit" ((rf "seRegions" (PVar "$der$b0")) (rf "seArena" (PVar "$der$b1")) (rf "seCopied" (PVar "$der$b2")) (rf "seAlone" (PVar "$der$b3")) (rf "seSkipped" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "SiteExit")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SiteExit" ((rf "seRegions" (PVar "$der$a0")) (rf "seArena" (PVar "$der$a1")) (rf "seCopied" (PVar "$der$a2")) (rf "seAlone" (PVar "$der$a3")) (rf "seSkipped" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SiteExit {")) (ELit (LString " seRegions = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", seArena = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", seCopied = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", seAlone = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", seSkipped = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "Limits" () ((variant "Limits" (ConNamed (field "lmBudget" (TyCon "Int")) (field "lmFloor" (TyCon "Int")) (field "lmSurvival" (TyCon "Int")) (field "lmShare" (TyCon "Int"))))) ())
(DTypeSig true "limitsFor" (TyFun (TyCon "Int") (TyCon "Limits")))
(DFunDef false "limitsFor" ((PVar "heap")) (ERecordCreate "Limits" ((fa "lmBudget" (EApp (EApp (EVar "max") (EBinOp "/" (EVar "heap") (ELit (LInt 8)))) (EBinOp "*" (ELit (LInt 1024)) (ELit (LInt 1024))))) (fa "lmFloor" (ELit (LInt 1024))) (fa "lmSurvival" (ELit (LInt 200))) (fa "lmShare" (ELit (LInt 5))))))
(DTypeSig false "number" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "number" ((PVar "text")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "parseInt") (EApp (EVar "trim") (EVar "text")))))
(DTypeSig false "censusRow" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CensusRow"))))
(DFunDef false "censusRow" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "regions-census "))) (EVar "line"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ": calls "))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "site") (PVar "counts")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", bytes "))) (EVar "counts"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "calls") (PVar "afterCalls")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " (largest "))) (EVar "afterCalls"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "bytes") (PVar "afterBytes")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "), outermost "))) (EVar "afterBytes"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "largest") (PVar "afterLargest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", deepest "))) (EVar "afterLargest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "outermost") (PVar "deepest")) () (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "site"))) (EApp (EVar "symbolNamed") (EVar "site"))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "CensusRow" ((fa "crSite" (EVar "site")) (fa "crCalls" (EApp (EVar "number") (EVar "calls"))) (fa "crBytes" (EApp (EVar "number") (EVar "bytes"))) (fa "crLargest" (EApp (EVar "number") (EVar "largest"))) (fa "crOutermost" (EApp (EVar "number") (EVar "outermost"))) (fa "crDeepest" (EApp (EVar "number") (EVar "deepest"))))))))))))))))))))))))))))))
(DTypeSig true "censusRows" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "CensusRow"))))
(DFunDef false "censusRows" ((PVar "report")) (EApp (EApp (EVar "filterMap") (EVar "censusRow")) (EApp (EVar "splitLines") (EVar "report"))))
(DTypeSig true "programCounts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "programCounts" ((PVar "report")) (EBlock (DoLet false true (PVar "line") (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "regions-program: allocated "))) (EVar "text"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", heap "))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "allocated") (PVar "heap")) () (EApp (EVar "Some") (ETuple (EApp (EVar "number") (EVar "allocated")) (EApp (EVar "number") (EVar "heap")))))))))))) (DoExpr (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (EVar "line")) (EApp (EVar "splitLines") (EVar "report")))))))
(DTypeSig true "siteExits" (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "SiteExit"))))
(DFunDef false "siteExits" ((PVar "report")) (EBlock (DoLet false true (PVar "line") (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "regions-site "))) (EVar "text"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ": regions "))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "site") (PVar "counts")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", arena bytes "))) (EVar "counts"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "regions") (PVar "afterRegions")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " (largest "))) (EVar "afterRegions"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "arena") (PVar "afterArena")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "), copied out "))) (EVar "afterArena"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "afterLargest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", close "))) (EVar "afterLargest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "copied") (PVar "afterCopied")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " s, alone "))) (EVar "afterCopied"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "afterClose")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", skipped "))) (EVar "afterClose"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "alone") (PVar "skipped")) () (EApp (EVar "Some") (ETuple (EVar "site") (ERecordCreate "SiteExit" ((fa "seRegions" (EApp (EVar "number") (EVar "regions"))) (fa "seArena" (EApp (EVar "number") (EVar "arena"))) (fa "seCopied" (EApp (EVar "number") (EVar "copied"))) (fa "seAlone" (EApp (EVar "number") (EVar "alone"))) (fa "seSkipped" (EApp (EVar "number") (EVar "skipped"))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "site") (PVar "e"))) (ELet false PWild (EAnnot (EVar "e") (TyCon "SiteExit")) (EApp (EApp (EApp (EVar "omInsert") (EVar "site")) (EVar "e")) (EVar "acc"))))) (EVar "omEmpty")) (EApp (EApp (EVar "filterMap") (EVar "line")) (EApp (EVar "splitLines") (EVar "report")))))))
(DTypeSig false "allocatesWithin" (TyFun (TyCon "Limits") (TyFun (TyCon "CensusRow") (TyCon "Bool"))))
(DFunDef false "allocatesWithin" ((PVar "limits") (PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "r") "crCalls") (ELit (LInt 0))) (EBinOp "<=" (EFieldAccess (EVar "r") "crLargest") (EFieldAccess (EVar "limits") "lmBudget"))) (EBinOp ">=" (EBinOp "/" (EFieldAccess (EVar "r") "crBytes") (EFieldAccess (EVar "r") "crCalls")) (EFieldAccess (EVar "limits") "lmFloor"))))
(DTypeSig true "eligibleSites" (TyFun (TyCon "Limits") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))
(DFunDef false "eligibleSites" ((PVar "limits") (PVar "rows")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "&&" (EApp (EApp (EVar "allocatesWithin") (EVar "limits")) (EVar "r")) (EBinOp "<=" (EFieldAccess (EVar "r") "crDeepest") (ELit (LInt 1))))))) (EVar "rows")))
(DTypeSig true "reenteredSites" (TyFun (TyCon "Limits") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))
(DFunDef false "reenteredSites" ((PVar "limits") (PVar "rows")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "&&" (EApp (EApp (EVar "allocatesWithin") (EVar "limits")) (EVar "r")) (EBinOp ">" (EFieldAccess (EVar "r") "crDeepest") (ELit (LInt 1))))))) (EVar "rows")))
(DTypeSig true "copiedShare" (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyCon "SiteExit") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "copiedShare" ((PVar "limits") (PVar "allocated") (PVar "e")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "e") "seRegions") (ELit (LInt 0))) (EBinOp ">=" (EBinOp "/" (EFieldAccess (EVar "e") "seAlone") (EFieldAccess (EVar "e") "seRegions")) (EFieldAccess (EVar "limits") "lmFloor"))) (EBinOp ">=" (EBinOp "*" (EFieldAccess (EVar "e") "seAlone") (ELit (LInt 1000))) (EBinOp "*" (EVar "allocated") (EFieldAccess (EVar "limits") "lmShare")))) (EApp (EVar "Some") (EBinOp "/" (EBinOp "*" (EFieldAccess (EVar "e") "seCopied") (ELit (LInt 1000))) (EApp (EApp (EVar "max") (EFieldAccess (EVar "e") "seAlone")) (ELit (LInt 1))))) (EVar "None")))
(DTypeSig true "candidateSites" (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "SiteExit")) (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))))
(DFunDef false "candidateSites" ((PVar "limits") (PVar "allocated") (PVar "exits") (PVar "rows")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) () (EMatch (EApp (EApp (EApp (EVar "copiedShare") (EVar "limits")) (EVar "allocated")) (EVar "e")) (arm (PCon "Some" (PVar "share")) () (EBinOp "<=" (EVar "share") (EFieldAccess (EVar "limits") "lmSurvival"))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EVar "False")))))) (EVar "rows")))
(DTypeSig true "chosenSites" (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))))
(DFunDef false "chosenSites" ((PVar "limits") (PVar "allocated") (PVar "candidates") (PVar "rows")) (EApp (EVar "reverse") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (ELet false PWild (EAnnot (EVar "a") (TyCon "CensusRow")) (ELet false PWild (EAnnot (EVar "b") (TyCon "CensusRow")) (EApp (EApp (EVar "compare") (EFieldAccess (EVar "a") "crOutermost")) (EFieldAccess (EVar "b") "crOutermost")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "crSite")) (EVar "candidates")) (EBinOp ">" (EFieldAccess (EVar "r") "crOutermost") (ELit (LInt 0)))) (EBinOp ">=" (EBinOp "*" (EFieldAccess (EVar "r") "crOutermost") (ELit (LInt 1000))) (EBinOp "*" (EVar "allocated") (EFieldAccess (EVar "limits") "lmShare"))))))) (EVar "rows")))))
(DTypeSig true "keptSites" (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "SiteExit")) (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))))
(DFunDef false "keptSites" ((PVar "limits") (PVar "allocated") (PVar "exits") (PVar "chosen")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "e") "seRegions") (ELit (LInt 0))) (EBinOp ">=" (EBinOp "/" (EFieldAccess (EVar "e") "seArena") (EFieldAccess (EVar "e") "seRegions")) (EFieldAccess (EVar "limits") "lmFloor"))) (EBinOp ">=" (EBinOp "*" (EFieldAccess (EVar "e") "seArena") (ELit (LInt 1000))) (EBinOp "*" (EVar "allocated") (EFieldAccess (EVar "limits") "lmShare")))) (EBinOp "<=" (EBinOp "*" (EFieldAccess (EVar "e") "seCopied") (ELit (LInt 1000))) (EBinOp "*" (EFieldAccess (EVar "limits") "lmSurvival") (EFieldAccess (EVar "e") "seArena"))))) (arm (PCon "None") () (EVar "False")))))) (EVar "chosen")))
(DTypeSig true "placedSite" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SiteExit")) (TyFun (TyCon "CensusRow") (TyCon "PlacedSite"))))
(DFunDef false "placedSite" ((PVar "exits") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "held") (PVar "copied")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) () (ETuple (EFieldAccess (EVar "e") "seArena") (EFieldAccess (EVar "e") "seCopied"))) (arm (PCon "None") () (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))) (DoExpr (ERecordCreate "PlacedSite" ((fa "psFunction" (EFieldAccess (EVar "r") "crSite")) (fa "psCalls" (EFieldAccess (EVar "r") "crCalls")) (fa "psLargest" (EFieldAccess (EVar "r") "crLargest")) (fa "psHeld" (EVar "held")) (fa "psCopied" (EVar "copied")))))))
(DTypeSig false "nameBytes" (TyCon "Int"))
(DFunDef false "nameBytes" () (ELit (LInt 511)))
(DTypeSig false "namesLimit" (TyCon "Int"))
(DFunDef false "namesLimit" () (ELit (LInt 120000)))
(DTypeSig true "sitesWithin" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))
(DFunDef false "sitesWithin" ((PVar "limit") (PVar "rows")) (EBlock (DoLet false false (PVar "largestFirst") (EApp (EVar "reverse") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (ELet false PWild (EAnnot (EVar "a") (TyCon "CensusRow")) (ELet false PWild (EAnnot (EVar "b") (TyCon "CensusRow")) (EApp (EApp (EVar "compare") (EFieldAccess (EVar "a") "crBytes")) (EFieldAccess (EVar "b") "crBytes")))))) (EVar "rows")))) (DoLet false false (PVar "step") (ELam ((PTuple (PVar "used") (PVar "kept")) (PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBlock (DoLet false false (PVar "size") (EBinOp "+" (EApp (EVar "byteLength") (EFieldAccess (EVar "r") "crSite")) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "<=" (EBinOp "+" (EVar "used") (EVar "size")) (EVar "limit")) (ETuple (EBinOp "+" (EVar "used") (EVar "size")) (EBinOp "::" (EVar "r") (EVar "kept"))) (ETuple (EVar "limit") (EVar "kept")))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "step")) (ETuple (ELit (LInt 0)) (EListLit))) (EVar "largestFirst")))))))
(DTypeSig false "namesOf" (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesOf" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EFieldAccess (EVar "r") "crSite")))) (EVar "rows")))
(DTypeSig false "siteNames" (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyCon "String")))
(DFunDef false "siteNames" ((PVar "rows")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EVar "namesOf") (EVar "rows"))))
(DTypeSig false "modeVariables" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "modeVariables" () (EListLit (ELit (LString "MEDAKA_REGIONS")) (ELit (LString "MEDAKA_REGIONS_CENSUS")) (ELit (LString "MEDAKA_REGIONS_SITES")) (ELit (LString "MEDAKA_REGIONS_EVERY")) (ELit (LString "MEDAKA_REGIONS_VERIFY")) (ELit (LString "MEDAKA_REGIONS_BREAK")) (ELit (LString "MEDAKA_REGIONS_STATS")) (ELit (LString "MEDAKA_REGIONS_STATS_FILE")) (ELit (LString "MEDAKA_REGIONS_PROCESS"))))
(DTypeSig false "profileRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "profileRun" ((PVar "what") (PVar "killed") (PVar "mode") (PVar "report") (PVar "command")) (EBlock (DoLet false false (PVar "unset") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "-u ")) (EVar "$sec$s")))) (EVar "modeVariables")))) (DoLet false false (PVar "started") (EBinOp "++" (EBinOp "++" (ELit (LString "exec env ")) (EApp (EVar "$core.display") (EVar "unset"))) (ELit (LString " \"MEDAKA_REGIONS_PROCESS=$$\" \"$@\" < /dev/null")))) (DoLet false false (PVar "words") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "mode") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_REGIONS_STATS_FILE=")) (EApp (EVar "$core.display") (EVar "report"))) (ELit (LString ""))))) (EListLit (ELit (LString "sh")) (ELit (LString "-c")) (ELit (LString "exec \"$0\" \"$@\"")))) (EVar "command"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "started") (ELit (LString "sh"))) (EVar "words"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the program could not be run for ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "report"))))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EBlock (DoLet false false (PVar "cause") (EIf (EBinOp ">" (EVar "code") (ELit (LInt 128))) (EVar "killed") (EListLit))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the program's run for ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " ended with status "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString "; its last lines on standard error:"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EApp (EVar "takeEnd") (ELit (LInt 12))) (EApp (EVar "splitLines") (EApp (EVar "trim") (EVar "err"))))) (EVar "cause"))))))))))))
(DData Private "Profile" () ((variant "Profile" (ConNamed (field "pfPlacement" (TyCon "Placement")) (field "pfCalled" (TyCon "Int")) (field "pfEligible" (TyCon "Int")) (field "pfCandidates" (TyCon "Int")) (field "pfReentered" (TyApp (TyCon "List") (TyCon "String"))) (field "pfUnmeasured" (TyApp (TyCon "List") (TyCon "String"))) (field "pfUnnamed" (TyApp (TyCon "List") (TyCon "String"))) (field "pfUnclosed" (TyApp (TyCon "List") (TyCon "String"))) (field "pfShort" (TyApp (TyCon "List") (TyCon "String"))) (field "pfRegions" (TyCon "Int")) (field "pfAllocatedAgain" (TyCon "Int"))))) ())
(DTypeSig false "framesHeld" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "framesHeld" () (EListLit (ELit (LString "This run is of the program built with every function a region site, where each function holds its stack frame until it returns: a program that loops through a function value or a method can run out of stack here and not when it is built plainly."))))
(DTypeSig false "profileOf" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Profile"))))))))))
(DFunDef false "profileOf" ((PVar "budget") (PVar "dir") (PVar "input") (PVar "plain") (PVar "binary") (PVar "arguments")) (ELet false (PVar "command") (EBinOp "::" (EVar "binary") (EVar "arguments")) (ELet false (PVar "census") (ELit (LString "MEDAKA_REGIONS_CENSUS=1")) (ELet false (PVar "counted") (ELam ((PVar "what")) (EApp (EApp (EVar "profileRun") (EVar "what")) (EVar "framesHeld"))) (ELet false (PVar "listed") (ELam ((PVar "what")) (ELam ((PVar "file")) (ELam ((PVar "rows")) (EApp (EApp (EApp (EApp (EVar "counted") (EVar "what")) (EListLit (EVar "census") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_REGIONS_SITES=")) (EApp (EVar "$core.display") (EApp (EVar "siteNames") (EVar "rows")))) (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))) (EVar "command"))))) (ELet false (PVar "opened") (ELam ((PVar "what")) (ELam ((PVar "file")) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "counted") (EVar "what")) (EListLit (ELit (LString "MEDAKA_REGIONS=1")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_REGIONS_SITES=")) (EApp (EVar "$core.display") (EApp (EVar "siteNames") (EVar "rows")))) (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))) (EVar "command"))) (ELam ((PVar "report")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "regions: opened "))) (EVar "report")) (EApp (EVar "Ok") (EVar "report")) (EApp (EVar "Err") (ELit (LString "the program opened no region under MEDAKA_REGIONS=1: it is linked with a collector that offers none (runtime/medaka_rt.c, \"regions\"), so there is nothing to place"))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "profileRun") (ELit (LString "its size"))) (EListLit)) (EListLit (EVar "census"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/size")))) (EBinOp "::" (EVar "plain") (EVar "arguments")))) (ELam ((PVar "alone")) (ELet false (PVar "unreported") (ELam ((PVar "what")) (EBinOp "++" (EBinOp "++" (ELit (LString "the program's run for ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " wrote no report under MEDAKA_REGIONS_CENSUS=1 (runtime/medaka_rt.c, \"regions\")")))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "programCounts") (EVar "alone")) (arm (PCon "Some" (PTuple PWild (PVar "size"))) () (EApp (EVar "Ok") (EVar "size"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "unreported") (ELit (LString "its size"))))))) (ELam ((PVar "heap")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "counted") (ELit (LString "the census"))) (EListLit (EVar "census"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/census")))) (EVar "command"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "programCounts") (EVar "first")) (arm (PCon "Some" (PTuple (PVar "bytes") PWild)) () (EApp (EVar "Ok") (EVar "bytes"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "unreported") (ELit (LString "the census"))))))) (ELam ((PVar "allocated")) (ELet false (PVar "asked") (EApp (EVar "limitsFor") (EVar "heap")) (ELet false (PVar "limits") (ERecordUpdate (EVar "asked") ((fa "lmBudget" (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "asked") "lmBudget")) (EVar "budget"))))) (ELet false (PVar "rows") (EApp (EVar "censusRows") (EVar "first")) (ELet false (PTuple (PVar "named") (PVar "unnamed")) (EApp (EApp (EVar "partition") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "&&" (EApp (EVar "functionNamed") (EFieldAccess (EVar "r") "crSite")) (EBinOp "<" (EApp (EVar "byteLength") (EFieldAccess (EVar "r") "crSite")) (EVar "nameBytes")))))) (EApp (EApp (EVar "eligibleSites") (EVar "limits")) (EVar "rows"))) (ELet false (PVar "eligible") (EApp (EApp (EVar "sitesWithin") (EVar "namesLimit")) (EVar "named")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "measuredExits") (ELam ((PVar "round")) (EApp (EApp (EVar "opened") (ELit (LString "the regions"))) (EBinOp "++" (EBinOp "++" (ELit (LString "regions")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "round")))) (ELit (LString "")))))) (EVar "eligible"))) (ELam ((PVar "measured")) (ELet false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "candidateSites") (EVar "limits")) (EVar "allocated")) (EFieldAccess (EVar "measured") "meExits")) (EVar "eligible")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settledSites") (ELam ((PVar "round")) (EApp (EApp (EVar "listed") (ELit (LString "the second census"))) (EBinOp "++" (EBinOp "++" (ELit (LString "listed")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "round")))) (ELit (LString "")))))) (ELam ((PVar "round") (PVar "level")) (EApp (EApp (EVar "listed") (ELit (LString "the census of the functions that fell short"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "short")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "round")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "level")))) (ELit (LString "")))))) (ELam ((PVar "round")) (EApp (EApp (EVar "opened") (ELit (LString "the placement"))) (EBinOp "++" (EBinOp "++" (ELit (LString "placed")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "round")))) (ELit (LString "")))))) (EVar "limits")) (EVar "allocated")) (EVar "candidates"))) (ELam ((PVar "settled")) (ELet false (PVar "sites") (EApp (EVar "reverse") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (ELet false PWild (EAnnot (EVar "a") (TyCon "PlacedSite")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PlacedSite")) (EApp (EApp (EVar "compare") (EFieldAccess (EVar "a") "psHeld")) (EFieldAccess (EVar "b") "psHeld")))))) (EApp (EApp (EVar "map") (EApp (EVar "placedSite") (EFieldAccess (EVar "settled") "stExits"))) (EFieldAccess (EVar "settled") "stSites")))) (EApp (EVar "Ok") (ERecordCreate "Profile" ((fa "pfPlacement" (ERecordCreate "Placement" ((fa "plProgram" (EVar "input")) (fa "plArguments" (EVar "arguments")) (fa "plAllocated" (EVar "allocated")) (fa "plHeap" (EVar "heap")) (fa "plBudget" (EFieldAccess (EVar "limits") "lmBudget")) (fa "plFloor" (EFieldAccess (EVar "limits") "lmFloor")) (fa "plSurvival" (EFieldAccess (EVar "limits") "lmSurvival")) (fa "plShare" (EFieldAccess (EVar "limits") "lmShare")) (fa "plSites" (EVar "sites"))))) (fa "pfCalled" (EApp (EVar "length") (EVar "rows"))) (fa "pfEligible" (EBinOp "+" (EApp (EVar "length") (EVar "eligible")) (EApp (EVar "length") (EVar "unnamed")))) (fa "pfCandidates" (EApp (EVar "length") (EVar "candidates"))) (fa "pfReentered" (EApp (EVar "namesOf") (EApp (EApp (EVar "reenteredSites") (EVar "limits")) (EVar "rows")))) (fa "pfUnmeasured" (EApp (EVar "namesOf") (EFieldAccess (EVar "measured") "meSkipped"))) (fa "pfUnnamed" (EApp (EVar "namesOf") (EVar "unnamed"))) (fa "pfUnclosed" (EApp (EVar "namesOf") (EFieldAccess (EVar "measured") "meUnclosed"))) (fa "pfShort" (EApp (EVar "namesOf") (EFieldAccess (EVar "settled") "stShort"))) (fa "pfRegions" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "sum") (PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EFieldAccess (EVar "settled") "stExits")) (arm (PCon "Some" (PVar "e")) () (EBinOp "+" (EVar "sum") (EFieldAccess (EVar "e") "seRegions"))) (arm (PCon "None") () (EVar "sum")))))) (ELit (LInt 0))) (EFieldAccess (EVar "settled") "stSites"))) (fa "pfAllocatedAgain" (EApp (EApp (EVar "optionOr") (EVar "allocated")) (EFieldAccess (EVar "settled") "stAllocated"))))))))))))))))))))))))))))))))
(DTypeSig false "measureRounds" (TyCon "Int"))
(DFunDef false "measureRounds" () (ELit (LInt 8)))
(DData Private "Measured" () ((variant "Measured" (ConNamed (field "meExits" (TyApp (TyCon "OrdMap") (TyCon "SiteExit"))) (field "meSkipped" (TyApp (TyCon "List") (TyCon "CensusRow"))) (field "meUnclosed" (TyApp (TyCon "List") (TyCon "CensusRow")))))) ())
(DTypeSig false "measuredExits" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Measured"))))))
(DFunDef false "measuredExits" ((PVar "opened") (PVar "eligible")) (EBlock (DoLet false true (PVar "measure") (ELam ((PVar "round")) (ELam ((PVar "sites")) (ELam ((PVar "known")) (ELam ((PVar "unclosed")) (EIf (EApp (EVar "isEmpty") (EVar "sites")) (EApp (EVar "Ok") (ERecordCreate "Measured" ((fa "meExits" (EVar "known")) (fa "meSkipped" (EListLit)) (fa "meUnclosed" (EVar "unclosed"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "opened") (EVar "round")) (EVar "sites"))) (ELam ((PVar "report")) (ELet false (PVar "exits") (EApp (EVar "siteExits") (EVar "report")) (ELet false (PVar "lacking") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) () (EBinOp ">" (EFieldAccess (EVar "e") "seSkipped") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))) (ELet false (PVar "left") (EApp (EApp (EVar "filter") (EVar "lacking")) (EVar "sites")) (ELet false (PVar "silent") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")))))) (EVar "sites")) (ELet false (PVar "known2") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) ((GBool (EBinOp "==" (EFieldAccess (EVar "e") "seSkipped") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "r") "crSite")) (EVar "e")) (EVar "acc"))) (arm PWild () (EVar "acc")))))) (EVar "known")) (EVar "sites")) (ELet false (PVar "unclosed2") (EBinOp "++" (EVar "unclosed") (EVar "silent")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isEmpty") (EVar "left")) (EBinOp "==" (EApp (EVar "length") (EVar "left")) (EApp (EVar "length") (EVar "sites")))) (EBinOp ">=" (EVar "round") (EVar "measureRounds"))) (EApp (EVar "Ok") (ERecordCreate "Measured" ((fa "meExits" (EVar "known2")) (fa "meSkipped" (EVar "left")) (fa "meUnclosed" (EVar "unclosed2"))))) (EApp (EApp (EApp (EApp (EVar "measure") (EBinOp "+" (EVar "round") (ELit (LInt 1)))) (EVar "left")) (EVar "known2")) (EVar "unclosed2"))))))))))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "measure") (ELit (LInt 1))) (EVar "eligible")) (EVar "omEmpty")) (EListLit)))))
(DTypeSig false "settleRounds" (TyCon "Int"))
(DFunDef false "settleRounds" () (ELit (LInt 8)))
(DData Private "Settled" () ((variant "Settled" (ConNamed (field "stSites" (TyApp (TyCon "List") (TyCon "CensusRow"))) (field "stExits" (TyApp (TyCon "OrdMap") (TyCon "SiteExit"))) (field "stAllocated" (TyApp (TyCon "Option") (TyCon "Int"))) (field "stShort" (TyApp (TyCon "List") (TyCon "CensusRow")))))) ())
(DTypeSig false "innerShort" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CensusRow"))))))))
(DFunDef false "innerShort" (PWild PWild (PList (PVar "one"))) (EApp (EVar "Ok") (EListLit (EVar "one"))))
(DFunDef false "innerShort" ((PVar "inside") (PVar "level") (PVar "short")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inside") (EVar "level")) (EVar "short"))) (ELam ((PVar "census")) (ELet false (PVar "within") (EApp (EApp (EVar "omFromNames") (EApp (EVar "namesOf") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "<" (EFieldAccess (EVar "r") "crOutermost") (EFieldAccess (EVar "r") "crBytes"))))) (EApp (EVar "censusRows") (EVar "census"))))) (EVar "omEmpty")) (ELet false (PVar "inner") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "crSite")) (EVar "within"))))) (EVar "short")) (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EVar "inner")) (EBinOp "==" (EApp (EVar "length") (EVar "inner")) (EApp (EVar "length") (EVar "short")))) (EApp (EVar "Ok") (EVar "short")) (EApp (EApp (EApp (EVar "innerShort") (EVar "inside")) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EVar "inner"))))))))
(DTypeSig false "settledSites" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Settled"))))))))))
(DFunDef false "settledSites" ((PVar "listed") (PVar "inside") (PVar "opened") (PVar "limits") (PVar "allocated") (PVar "candidates")) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "rows")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "namesOf") (EVar "rows"))) (EVar "omEmpty")))) (DoLet false true (PVar "without") (ELam ((PVar "names")) (ELam ((PVar "rows")) (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "crSite")) (EVar "names")))))) (EVar "rows"))))) (DoLet false true (PVar "none") (ELam ((PVar "counted")) (ERecordCreate "Settled" ((fa "stSites" (EListLit)) (fa "stExits" (EVar "omEmpty")) (fa "stAllocated" (EVar "counted")) (fa "stShort" (EListLit)))))) (DoLet false true (PVar "settle") (ELam ((PVar "round")) (ELam ((PVar "pool")) (ELam ((PVar "again")) (EIf (EApp (EVar "isEmpty") (EVar "pool")) (EApp (EVar "Ok") (EApp (EVar "none") (EVar "again"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "listed") (EVar "round")) (EVar "pool"))) (ELam ((PVar "census")) (ELet false (PVar "counted") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "programCounts") (EVar "census"))) (ELet false (PVar "chosen") (EApp (EApp (EApp (EApp (EVar "chosenSites") (EVar "limits")) (EVar "allocated")) (EApp (EVar "named") (EVar "pool"))) (EApp (EVar "censusRows") (EVar "census"))) (EIf (EApp (EVar "isEmpty") (EVar "chosen")) (EApp (EVar "Ok") (EApp (EVar "none") (EVar "counted"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "opened") (EVar "round")) (EVar "chosen"))) (ELam ((PVar "report")) (ELet false (PVar "exits") (EApp (EVar "siteExits") (EVar "report")) (ELet false (PVar "kept") (EApp (EApp (EApp (EApp (EVar "keptSites") (EVar "limits")) (EVar "allocated")) (EVar "exits")) (EVar "chosen")) (ELet false (PVar "short") (EApp (EApp (EVar "without") (EApp (EVar "named") (EVar "kept"))) (EVar "chosen")) (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EVar "short")) (EBinOp ">=" (EVar "round") (EVar "settleRounds"))) (EApp (EVar "Ok") (ERecordCreate "Settled" ((fa "stSites" (EVar "kept")) (fa "stExits" (EVar "exits")) (fa "stAllocated" (EVar "counted")) (fa "stShort" (EVar "short"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "innerShort") (EApp (EVar "inside") (EVar "round"))) (ELit (LInt 1))) (EVar "short"))) (ELam ((PVar "dropped")) (EApp (EApp (EApp (EVar "settle") (EBinOp "+" (EVar "round") (ELit (LInt 1)))) (EApp (EApp (EVar "without") (EApp (EVar "named") (EVar "dropped"))) (EVar "pool"))) (EVar "counted")))))))))))))))))))) (DoExpr (EApp (EApp (EApp (EVar "settle") (ELit (LInt 1))) (EVar "candidates")) (EVar "None")))))
(DTypeSig true "profileLines" (TyFun (TyCon "Profile") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "profileLines" ((PVar "found") (PVar "path")) (EBlock (DoLet false false (PVar "p") (EFieldAccess (EVar "found") "pfPlacement")) (DoLet false false (PVar "n") (EVar "intToString")) (DoLet false true (PVar "column") (ELam ((PVar "width")) (ELam ((PVar "text")) (EApp (EApp (EApp (EVar "padLeft") (EVar "width")) (ELit (LChar " "))) (EVar "text"))))) (DoLet false false (PVar "siteLine") (ELam ((PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 14))) (EApp (EVar "n") (EFieldAccess (EVar "s") "psHeld"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 12))) (EApp (EVar "n") (EFieldAccess (EVar "s") "psCopied"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 10))) (EApp (EVar "n") (EFieldAccess (EVar "s") "psCalls"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 14))) (EApp (EVar "n") (EFieldAccess (EVar "s") "psLargest"))))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "psFunction"))) (ELit (LString "")))))) (DoLet false true (PVar "total") (ELam ((PVar "field")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "sum") (PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EBinOp "+" (EVar "sum") (EApp (EVar "field") (EVar "s")))))) (ELit (LInt 0))) (EFieldAccess (EVar "p") "plSites")))) (DoLet false false (PVar "held") (EApp (EVar "total") (ELam ((PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EFieldAccess (EVar "s") "psHeld"))))) (DoLet false false (PVar "copied") (EApp (EVar "total") (ELam ((PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EFieldAccess (EVar "s") "psCopied"))))) (DoLet false false (PVar "program") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "plProgram"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plAllocated")))) (ELit (LString " bytes allocated, in a heap that held "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plHeap")))) (ELit (LString " at most")))) (DoLet false false (PVar "functions") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "functions called: ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfCalled")))) (ELit (LString "; with calls of "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plFloor")))) (ELit (LString " bytes or more on average and never over "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plBudget")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfEligible")))) (ELit (LString "; of those, with regions that held "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plFloor")))) (ELit (LString " bytes or more each and "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plShare")))) (ELit (LString " thousandths of the program's bytes or more together, and copied out "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plSurvival")))) (ELit (LString " thousandths or less: "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfCandidates")))) (ELit (LString "; placed, as the ones that still do with the others open: "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EApp (EVar "length") (EFieldAccess (EVar "p") "plSites"))))) (ELit (LString "")))) (DoLet false false (PVar "heading") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 14))) (ELit (LString "held"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 12))) (ELit (LString "copied"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 10))) (ELit (LString "calls"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 14))) (ELit (LString "largest call"))))) (ELit (LString "  function")))) (DoLet false false (PVar "measured") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "with regions at these the program opened ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfRegions")))) (ELit (LString " regions, which held "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EVar "held")))) (ELit (LString " of the "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plAllocated")))) (ELit (LString " bytes it allocated ("))) (EApp (EVar "$core.display") (EApp (EVar "n") (EBinOp "/" (EBinOp "*" (EVar "held") (ELit (LInt 1000))) (EApp (EApp (EVar "max") (EFieldAccess (EVar "p") "plAllocated")) (ELit (LInt 1))))))) (ELit (LString " thousandths) and copied "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EVar "copied")))) (ELit (LString " out")))) (DoLet false false (PVar "legend") (ELit (LString "held, copied: the bytes in the arenas of the function's regions, and those copied out when they closed; largest call: the most the collector handed one call"))) (DoLet false false (PVar "table") (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "p") "plSites")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no function is placed: none of those measured has regions that hold ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plShare")))) (ELit (LString " thousandths of the program's bytes and copy out "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plSurvival")))) (ELit (LString " thousandths or less of them")))) (EBinOp "::" (EVar "heading") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "siteLine")) (EFieldAccess (EVar "p") "plSites")) (EListLit (EVar "measured") (EVar "legend")))))) (DoLet false false (PVar "reentered") (EApp (EApp (EVar "leftOut") (ELit (LString "entered again inside a call of themselves"))) (EFieldAccess (EVar "found") "pfReentered"))) (DoLet false false (PVar "unmeasured") (EApp (EApp (EVar "leftOut") (ELit (LString "not measured, since 16 regions were open around some of their calls in each run that listed them"))) (EFieldAccess (EVar "found") "pfUnmeasured"))) (DoLet false false (PVar "unnamed") (EApp (EApp (EVar "leftOut") (EBinOp "++" (EBinOp "++" (ELit (LString "with a name no placement holds (a comma, a `*`, a tab, a space at an end, or ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EVar "nameBytes")))) (ELit (LString " bytes or more)")))) (EFieldAccess (EVar "found") "pfUnnamed"))) (DoLet false false (PVar "unclosed") (EApp (EApp (EVar "leftOut") (ELit (LString "with no region closed in the run: the program ended inside their calls, or did not call them there"))) (EFieldAccess (EVar "found") "pfUnclosed"))) (DoLet false false (PVar "unsettled") (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "found") "pfShort")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: the choice did not settle in ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EVar "settleRounds")))) (ELit (LString " rounds: the figures above are of a run that also had regions at these, which fell short there, and no function their calls cover was tried: "))) (EApp (EVar "$core.display") (EApp (EVar "firstFive") (EFieldAccess (EVar "found") "pfShort")))) (ELit (LString "")))))) (DoLet false false (PVar "drift") (EIf (EApp (EApp (EVar "differs") (EFieldAccess (EVar "p") "plAllocated")) (EFieldAccess (EVar "found") "pfAllocatedAgain")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: the runs differ: one allocated ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plAllocated")))) (ELit (LString " bytes and another "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfAllocatedAgain")))) (ELit (LString "; the placement is of runs that do the same work")))) (EListLit))) (DoExpr (EBinOp "::" (EVar "program") (EBinOp "::" (EVar "functions") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "table") (EVar "reentered")) (EVar "unnamed")) (EVar "unmeasured")) (EVar "unclosed")) (EVar "unsettled")) (EVar "drift")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))))))
(DTypeSig false "firstFive" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstFive" ((PVar "names")) (EBlock (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "names")) (ELit (LInt 5))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "names")) (ELit (LInt 5)))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 5))) (EVar "names"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))
(DTypeSig false "leftOut" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "leftOut" (PWild (PList)) (EListLit))
(DFunDef false "leftOut" ((PVar "why") (PVar "names")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "left out, ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "firstFive") (EVar "names")))) (ELit (LString "")))))
(DTypeSig false "differs" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "differs" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "gap") (EIf (EBinOp ">" (EVar "a") (EVar "b")) (EBinOp "-" (EVar "a") (EVar "b")) (EBinOp "-" (EVar "b") (EVar "a")))) (DoExpr (EBinOp ">" (EBinOp "*" (EVar "gap") (ELit (LInt 20))) (EApp (EApp (EVar "max") (EVar "a")) (EVar "b"))))))
(DTypeSig true "runRegions" (TyFun (TyFun (TyCon "ProfileBuild") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))) (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "runRegions" ((PVar "build") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList (PVar "input")) () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refused") (EBinOp "++" (EBinOp "++" (ELit (LString "could not create a scratch directory: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "code") (EApp (EApp (EApp (EApp (EVar "profileIn") (EVar "build")) (EVar "a")) (EVar "dir")) (EVar "input"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "dir"))) (DoExpr (EVar "code")))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka regions <file.mdk> [-o <placement>] [--budget <bytes>] [--allow-internal] [-- <argument>...]")))) (DoExpr (ELit (LInt 1)))))))
(DTypeSig false "refused" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "refused" ((PVar "why")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka regions: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "profileIn" (TyFun (TyFun (TyCon "ProfileBuild") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))) (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))))
(DFunDef false "profileIn" ((PVar "build") (PVar "a") (PVar "dir") (PVar "input")) (EBlock (DoLet false false (PVar "plain") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/plain")))) (DoLet false false (PVar "binary") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/profile")))) (DoLet false false (PVar "path") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "placementPathFor") (EVar "input")))) (EApp (EApp (EVar "lastValue") (ELit (LString "-o"))) (EVar "a")))) (DoLet false false (PVar "built") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "build") (EVar "WithoutSites")) (EVar "input")) (EVar "plain"))) (ELam (PWild) (EApp (EApp (EApp (EVar "build") (EVar "EveryFunction")) (EVar "input")) (EVar "binary"))))) (DoExpr (EMatch (EApp (EApp (EVar "flagInt") (ELit (LString "--budget"))) (EVar "a")) (arm (PCon "Some" (PVar "bytes")) ((GBool (EBinOp "<" (EVar "bytes") (ELit (LInt 1))))) (EApp (EVar "refused") (ELit (LString "--budget: a number of bytes, 1 or more")))) (arm (PVar "budget") () (EMatch (EVar "built") (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "why"))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "profileOf") (EVar "budget")) (EVar "dir")) (EVar "input")) (EVar "plain")) (EVar "binary")) (EFieldAccess (EVar "a") "rest")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refused") (EVar "why"))) (arm (PCon "Ok" (PVar "found")) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EApp (EVar "renderPlacement") (EFieldAccess (EVar "found") "pfPlacement"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refused") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PLit LUnit)) () (EBlock (DoExpr (EApp (EVar "println") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "profileLines") (EVar "found")) (EVar "path"))))) (DoExpr (ELit (LInt 0)))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" false) (mem "Trailing" true) (mem "flagInt" false) (mem "intValue" false) (mem "lastValue" false) (mem "spec" false) (mem "switch" false) (mem "value" false) (mem "withStrictDash" false) (mem "withTrailing" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "cleanupTempDir" false) (mem "makeTempDir" false))))
(DUse false (UseGroup ("driver" "region_placement") ((mem "PlacedSite" true) (mem "Placement" true) (mem "functionNamed" false) (mem "placementPathFor" false) (mem "renderPlacement" false) (mem "symbolNamed" false))))
(DUse false (UseGroup ("int") ((mem "parse" false "parseInt"))))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "head" false) (mem "partition" false) (mem "reverse" false) (mem "sortBy" false) (mem "take" false) (mem "takeEnd" false))))
(DUse false (UseGroup ("string") ((mem "byteLength" false) (mem "contains" false) (mem "join" false) (mem "padLeft" false) (mem "splitLines" false) (mem "splitOnce" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DTypeSig true "regionsHelpText" (TyCon "String"))
(DFunDef false "regionsHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka regions — Choose a program's region sites from runs of the program\n\n")) (ELit (LString "Usage:\n  medaka regions <file.mdk> [-o <placement>] [--budget <bytes>] [--allow-internal] [-- <argument>...]\n\n")) (ELit (LString "  <file.mdk>         the program's entry\n")) (ELit (LString "  -- <argument>...   the arguments the program is run with\n")) (ELit (LString "  -o <placement>     where the placement is written (default: <file.mdk> with\n")) (ELit (LString "                     `.regions.toml` in place of `.mdk`, where `medaka build` reads it)\n")) (ELit (LString "  --budget <bytes>   the most a call of a function may allocate for the function\n")) (ELit (LString "                     to be a site (default: an eighth of the most the program's\n")) (ELit (LString "                     heap held, and 1 MiB or more)\n")) (ELit (LString "  --allow-internal   permit internal-only externs outside stdlib/\n\n")) (ELit (LString "Builds the program with every function counted, runs it several times with the\n")) (ELit (LString "arguments given and an empty standard input, and writes the functions whose calls\n")) (ELit (LString "allocate much and keep little: a region at one frees what the call allocated when\n")) (ELit (LString "the call returns, and the collector never looks at it. `medaka build` makes those\n")) (ELit (LString "functions region sites. A region opens at a site when the built program runs under\n")) (ELit (LString "MEDAKA_REGIONS=1. Without it a site costs a call and a test, and holds its\n")) (ELit (LString "function's stack frame until the call returns.\n\n")) (ELit (LString "A function entered again inside a call of itself is never placed: a loop that\n")) (ELit (LString "runs through a function value would hold a frame for each turn at such a site.\n")) (ELit (LString "The placement is as good as the runs: give arguments that make the program do its\n")) (ELit (LString "ordinary work, and profile again when that work has changed.\n")))))
(DTypeSig true "regionsArgSpec" (TyCon "ArgSpec"))
(DFunDef false "regionsArgSpec" () (EApp (EApp (EVar "withTrailing") (EVar "TrailingAfterSeparator")) (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "regions"))) (EListLit (EApp (EApp (EVar "switch") (EListLit (ELit (LString "--allow-internal")))) (ELit (LString "permit internal-only externs outside stdlib/"))) (EApp (EApp (EApp (EVar "value") (EListLit (ELit (LString "-o")))) (ELit (LString "PATH"))) (ELit (LString "where the placement is written"))) (EApp (EApp (EApp (EVar "intValue") (EListLit (ELit (LString "--budget")))) (ELit (LString "BYTES"))) (ELit (LString "the most a call of a function may allocate for it to be a site"))))))))
(DData Public "ProfileBuild" () ((variant "WithoutSites" (ConPos)) (variant "EveryFunction" (ConPos))) ())
(DData Public "CensusRow" () ((variant "CensusRow" (ConNamed (field "crSite" (TyCon "String")) (field "crCalls" (TyCon "Int")) (field "crBytes" (TyCon "Int")) (field "crLargest" (TyCon "Int")) (field "crOutermost" (TyCon "Int")) (field "crDeepest" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "CensusRow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "CensusRow" ((rf "crSite" (PVar "$der$a0")) (rf "crCalls" (PVar "$der$a1")) (rf "crBytes" (PVar "$der$a2")) (rf "crLargest" (PVar "$der$a3")) (rf "crOutermost" (PVar "$der$a4")) (rf "crDeepest" (PVar "$der$a5"))) false) (PRec "CensusRow" ((rf "crSite" (PVar "$der$b0")) (rf "crCalls" (PVar "$der$b1")) (rf "crBytes" (PVar "$der$b2")) (rf "crLargest" (PVar "$der$b3")) (rf "crOutermost" (PVar "$der$b4")) (rf "crDeepest" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "CensusRow")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "CensusRow" ((rf "crSite" (PVar "$der$a0")) (rf "crCalls" (PVar "$der$a1")) (rf "crBytes" (PVar "$der$a2")) (rf "crLargest" (PVar "$der$a3")) (rf "crOutermost" (PVar "$der$a4")) (rf "crDeepest" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CensusRow {")) (ELit (LString " crSite = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", crCalls = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", crBytes = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", crLargest = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", crOutermost = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", crDeepest = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "SiteExit" () ((variant "SiteExit" (ConNamed (field "seRegions" (TyCon "Int")) (field "seArena" (TyCon "Int")) (field "seCopied" (TyCon "Int")) (field "seAlone" (TyCon "Int")) (field "seSkipped" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "SiteExit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SiteExit" ((rf "seRegions" (PVar "$der$a0")) (rf "seArena" (PVar "$der$a1")) (rf "seCopied" (PVar "$der$a2")) (rf "seAlone" (PVar "$der$a3")) (rf "seSkipped" (PVar "$der$a4"))) false) (PRec "SiteExit" ((rf "seRegions" (PVar "$der$b0")) (rf "seArena" (PVar "$der$b1")) (rf "seCopied" (PVar "$der$b2")) (rf "seAlone" (PVar "$der$b3")) (rf "seSkipped" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "SiteExit")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SiteExit" ((rf "seRegions" (PVar "$der$a0")) (rf "seArena" (PVar "$der$a1")) (rf "seCopied" (PVar "$der$a2")) (rf "seAlone" (PVar "$der$a3")) (rf "seSkipped" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SiteExit {")) (ELit (LString " seRegions = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", seArena = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", seCopied = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", seAlone = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", seSkipped = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "Limits" () ((variant "Limits" (ConNamed (field "lmBudget" (TyCon "Int")) (field "lmFloor" (TyCon "Int")) (field "lmSurvival" (TyCon "Int")) (field "lmShare" (TyCon "Int"))))) ())
(DTypeSig true "limitsFor" (TyFun (TyCon "Int") (TyCon "Limits")))
(DFunDef false "limitsFor" ((PVar "heap")) (ERecordCreate "Limits" ((fa "lmBudget" (EApp (EApp (EMethodRef "max") (EBinOp "/" (EVar "heap") (ELit (LInt 8)))) (EBinOp "*" (ELit (LInt 1024)) (ELit (LInt 1024))))) (fa "lmFloor" (ELit (LInt 1024))) (fa "lmSurvival" (ELit (LInt 200))) (fa "lmShare" (ELit (LInt 5))))))
(DTypeSig false "number" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "number" ((PVar "text")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "parseInt") (EApp (EVar "trim") (EVar "text")))))
(DTypeSig false "censusRow" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CensusRow"))))
(DFunDef false "censusRow" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "regions-census "))) (EVar "line"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ": calls "))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "site") (PVar "counts")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", bytes "))) (EVar "counts"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "calls") (PVar "afterCalls")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " (largest "))) (EVar "afterCalls"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "bytes") (PVar "afterBytes")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "), outermost "))) (EVar "afterBytes"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "largest") (PVar "afterLargest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", deepest "))) (EVar "afterLargest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "outermost") (PVar "deepest")) () (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "site"))) (EApp (EVar "symbolNamed") (EVar "site"))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "CensusRow" ((fa "crSite" (EVar "site")) (fa "crCalls" (EApp (EVar "number") (EVar "calls"))) (fa "crBytes" (EApp (EVar "number") (EVar "bytes"))) (fa "crLargest" (EApp (EVar "number") (EVar "largest"))) (fa "crOutermost" (EApp (EVar "number") (EVar "outermost"))) (fa "crDeepest" (EApp (EVar "number") (EVar "deepest"))))))))))))))))))))))))))))))
(DTypeSig true "censusRows" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "CensusRow"))))
(DFunDef false "censusRows" ((PVar "report")) (EApp (EApp (EMethodRef "filterMap") (EVar "censusRow")) (EApp (EVar "splitLines") (EVar "report"))))
(DTypeSig true "programCounts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "programCounts" ((PVar "report")) (EBlock (DoLet false true (PVar "line") (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "regions-program: allocated "))) (EVar "text"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", heap "))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "allocated") (PVar "heap")) () (EApp (EVar "Some") (ETuple (EApp (EVar "number") (EVar "allocated")) (EApp (EVar "number") (EVar "heap")))))))))))) (DoExpr (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (EVar "line")) (EApp (EVar "splitLines") (EVar "report")))))))
(DTypeSig true "siteExits" (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "SiteExit"))))
(DFunDef false "siteExits" ((PVar "report")) (EBlock (DoLet false true (PVar "line") (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString "regions-site "))) (EVar "text"))) (ELam ((PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ": regions "))) (EVar "body"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "site") (PVar "counts")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", arena bytes "))) (EVar "counts"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "regions") (PVar "afterRegions")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " (largest "))) (EVar "afterRegions"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "arena") (PVar "afterArena")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "), copied out "))) (EVar "afterArena"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "afterLargest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", close "))) (EVar "afterLargest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "copied") (PVar "afterCopied")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " s, alone "))) (EVar "afterCopied"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "afterClose")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ", skipped "))) (EVar "afterClose"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "alone") (PVar "skipped")) () (EApp (EVar "Some") (ETuple (EVar "site") (ERecordCreate "SiteExit" ((fa "seRegions" (EApp (EVar "number") (EVar "regions"))) (fa "seArena" (EApp (EVar "number") (EVar "arena"))) (fa "seCopied" (EApp (EVar "number") (EVar "copied"))) (fa "seAlone" (EApp (EVar "number") (EVar "alone"))) (fa "seSkipped" (EApp (EVar "number") (EVar "skipped"))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "site") (PVar "e"))) (ELet false PWild (EAnnot (EVar "e") (TyCon "SiteExit")) (EApp (EApp (EApp (EVar "omInsert") (EVar "site")) (EVar "e")) (EVar "acc"))))) (EVar "omEmpty")) (EApp (EApp (EMethodRef "filterMap") (EVar "line")) (EApp (EVar "splitLines") (EVar "report")))))))
(DTypeSig false "allocatesWithin" (TyFun (TyCon "Limits") (TyFun (TyCon "CensusRow") (TyCon "Bool"))))
(DFunDef false "allocatesWithin" ((PVar "limits") (PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "r") "crCalls") (ELit (LInt 0))) (EBinOp "<=" (EFieldAccess (EVar "r") "crLargest") (EFieldAccess (EVar "limits") "lmBudget"))) (EBinOp ">=" (EBinOp "/" (EFieldAccess (EVar "r") "crBytes") (EFieldAccess (EVar "r") "crCalls")) (EFieldAccess (EVar "limits") "lmFloor"))))
(DTypeSig true "eligibleSites" (TyFun (TyCon "Limits") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))
(DFunDef false "eligibleSites" ((PVar "limits") (PVar "rows")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "&&" (EApp (EApp (EVar "allocatesWithin") (EVar "limits")) (EVar "r")) (EBinOp "<=" (EFieldAccess (EVar "r") "crDeepest") (ELit (LInt 1))))))) (EVar "rows")))
(DTypeSig true "reenteredSites" (TyFun (TyCon "Limits") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))
(DFunDef false "reenteredSites" ((PVar "limits") (PVar "rows")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "&&" (EApp (EApp (EVar "allocatesWithin") (EVar "limits")) (EVar "r")) (EBinOp ">" (EFieldAccess (EVar "r") "crDeepest") (ELit (LInt 1))))))) (EVar "rows")))
(DTypeSig true "copiedShare" (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyCon "SiteExit") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "copiedShare" ((PVar "limits") (PVar "allocated") (PVar "e")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "e") "seRegions") (ELit (LInt 0))) (EBinOp ">=" (EBinOp "/" (EFieldAccess (EVar "e") "seAlone") (EFieldAccess (EVar "e") "seRegions")) (EFieldAccess (EVar "limits") "lmFloor"))) (EBinOp ">=" (EBinOp "*" (EFieldAccess (EVar "e") "seAlone") (ELit (LInt 1000))) (EBinOp "*" (EVar "allocated") (EFieldAccess (EVar "limits") "lmShare")))) (EApp (EVar "Some") (EBinOp "/" (EBinOp "*" (EFieldAccess (EVar "e") "seCopied") (ELit (LInt 1000))) (EApp (EApp (EMethodRef "max") (EFieldAccess (EVar "e") "seAlone")) (ELit (LInt 1))))) (EVar "None")))
(DTypeSig true "candidateSites" (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "SiteExit")) (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))))
(DFunDef false "candidateSites" ((PVar "limits") (PVar "allocated") (PVar "exits") (PVar "rows")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) () (EMatch (EApp (EApp (EApp (EVar "copiedShare") (EVar "limits")) (EVar "allocated")) (EVar "e")) (arm (PCon "Some" (PVar "share")) () (EBinOp "<=" (EVar "share") (EFieldAccess (EVar "limits") "lmSurvival"))) (arm (PCon "None") () (EVar "False")))) (arm (PCon "None") () (EVar "False")))))) (EVar "rows")))
(DTypeSig true "chosenSites" (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))))
(DFunDef false "chosenSites" ((PVar "limits") (PVar "allocated") (PVar "candidates") (PVar "rows")) (EApp (EVar "reverse") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (ELet false PWild (EAnnot (EVar "a") (TyCon "CensusRow")) (ELet false PWild (EAnnot (EVar "b") (TyCon "CensusRow")) (EApp (EApp (EMethodRef "compare") (EFieldAccess (EVar "a") "crOutermost")) (EFieldAccess (EVar "b") "crOutermost")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "crSite")) (EVar "candidates")) (EBinOp ">" (EFieldAccess (EVar "r") "crOutermost") (ELit (LInt 0)))) (EBinOp ">=" (EBinOp "*" (EFieldAccess (EVar "r") "crOutermost") (ELit (LInt 1000))) (EBinOp "*" (EVar "allocated") (EFieldAccess (EVar "limits") "lmShare"))))))) (EVar "rows")))))
(DTypeSig true "keptSites" (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "SiteExit")) (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))))
(DFunDef false "keptSites" ((PVar "limits") (PVar "allocated") (PVar "exits") (PVar "chosen")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "e") "seRegions") (ELit (LInt 0))) (EBinOp ">=" (EBinOp "/" (EFieldAccess (EVar "e") "seArena") (EFieldAccess (EVar "e") "seRegions")) (EFieldAccess (EVar "limits") "lmFloor"))) (EBinOp ">=" (EBinOp "*" (EFieldAccess (EVar "e") "seArena") (ELit (LInt 1000))) (EBinOp "*" (EVar "allocated") (EFieldAccess (EVar "limits") "lmShare")))) (EBinOp "<=" (EBinOp "*" (EFieldAccess (EVar "e") "seCopied") (ELit (LInt 1000))) (EBinOp "*" (EFieldAccess (EVar "limits") "lmSurvival") (EFieldAccess (EVar "e") "seArena"))))) (arm (PCon "None") () (EVar "False")))))) (EVar "chosen")))
(DTypeSig true "placedSite" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SiteExit")) (TyFun (TyCon "CensusRow") (TyCon "PlacedSite"))))
(DFunDef false "placedSite" ((PVar "exits") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "held") (PVar "copied")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) () (ETuple (EFieldAccess (EVar "e") "seArena") (EFieldAccess (EVar "e") "seCopied"))) (arm (PCon "None") () (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))) (DoExpr (ERecordCreate "PlacedSite" ((fa "psFunction" (EFieldAccess (EVar "r") "crSite")) (fa "psCalls" (EFieldAccess (EVar "r") "crCalls")) (fa "psLargest" (EFieldAccess (EVar "r") "crLargest")) (fa "psHeld" (EVar "held")) (fa "psCopied" (EVar "copied")))))))
(DTypeSig false "nameBytes" (TyCon "Int"))
(DFunDef false "nameBytes" () (ELit (LInt 511)))
(DTypeSig false "namesLimit" (TyCon "Int"))
(DFunDef false "namesLimit" () (ELit (LInt 120000)))
(DTypeSig true "sitesWithin" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "CensusRow")))))
(DFunDef false "sitesWithin" ((PVar "limit") (PVar "rows")) (EBlock (DoLet false false (PVar "largestFirst") (EApp (EVar "reverse") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (ELet false PWild (EAnnot (EVar "a") (TyCon "CensusRow")) (ELet false PWild (EAnnot (EVar "b") (TyCon "CensusRow")) (EApp (EApp (EMethodRef "compare") (EFieldAccess (EVar "a") "crBytes")) (EFieldAccess (EVar "b") "crBytes")))))) (EVar "rows")))) (DoLet false false (PVar "step") (ELam ((PTuple (PVar "used") (PVar "kept")) (PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBlock (DoLet false false (PVar "size") (EBinOp "+" (EApp (EVar "byteLength") (EFieldAccess (EVar "r") "crSite")) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "<=" (EBinOp "+" (EVar "used") (EVar "size")) (EVar "limit")) (ETuple (EBinOp "+" (EVar "used") (EVar "size")) (EBinOp "::" (EVar "r") (EVar "kept"))) (ETuple (EVar "limit") (EVar "kept")))))))) (DoExpr (EApp (EVar "reverse") (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (ETuple (ELit (LInt 0)) (EListLit))) (EVar "largestFirst")))))))
(DTypeSig false "namesOf" (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesOf" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EFieldAccess (EVar "r") "crSite")))) (EVar "rows")))
(DTypeSig false "siteNames" (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyCon "String")))
(DFunDef false "siteNames" ((PVar "rows")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EVar "namesOf") (EVar "rows"))))
(DTypeSig false "modeVariables" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "modeVariables" () (EListLit (ELit (LString "MEDAKA_REGIONS")) (ELit (LString "MEDAKA_REGIONS_CENSUS")) (ELit (LString "MEDAKA_REGIONS_SITES")) (ELit (LString "MEDAKA_REGIONS_EVERY")) (ELit (LString "MEDAKA_REGIONS_VERIFY")) (ELit (LString "MEDAKA_REGIONS_BREAK")) (ELit (LString "MEDAKA_REGIONS_STATS")) (ELit (LString "MEDAKA_REGIONS_STATS_FILE")) (ELit (LString "MEDAKA_REGIONS_PROCESS"))))
(DTypeSig false "profileRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "profileRun" ((PVar "what") (PVar "killed") (PVar "mode") (PVar "report") (PVar "command")) (EBlock (DoLet false false (PVar "unset") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "-u ")) (EVar "$sec$s")))) (EVar "modeVariables")))) (DoLet false false (PVar "started") (EBinOp "++" (EBinOp "++" (ELit (LString "exec env ")) (EApp (EVar "$core.display") (EVar "unset"))) (ELit (LString " \"MEDAKA_REGIONS_PROCESS=$$\" \"$@\" < /dev/null")))) (DoLet false false (PVar "words") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "mode") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_REGIONS_STATS_FILE=")) (EApp (EVar "$core.display") (EVar "report"))) (ELit (LString ""))))) (EListLit (ELit (LString "sh")) (ELit (LString "-c")) (ELit (LString "exec \"$0\" \"$@\"")))) (EVar "command"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "started") (ELit (LString "sh"))) (EVar "words"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the program could not be run for ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readFile") (EVar "report"))))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EBlock (DoLet false false (PVar "cause") (EIf (EBinOp ">" (EVar "code") (ELit (LInt 128))) (EVar "killed") (EListLit))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the program's run for ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " ended with status "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString "; its last lines on standard error:"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EApp (EVar "takeEnd") (ELit (LInt 12))) (EApp (EVar "splitLines") (EApp (EVar "trim") (EVar "err"))))) (EVar "cause"))))))))))))
(DData Private "Profile" () ((variant "Profile" (ConNamed (field "pfPlacement" (TyCon "Placement")) (field "pfCalled" (TyCon "Int")) (field "pfEligible" (TyCon "Int")) (field "pfCandidates" (TyCon "Int")) (field "pfReentered" (TyApp (TyCon "List") (TyCon "String"))) (field "pfUnmeasured" (TyApp (TyCon "List") (TyCon "String"))) (field "pfUnnamed" (TyApp (TyCon "List") (TyCon "String"))) (field "pfUnclosed" (TyApp (TyCon "List") (TyCon "String"))) (field "pfShort" (TyApp (TyCon "List") (TyCon "String"))) (field "pfRegions" (TyCon "Int")) (field "pfAllocatedAgain" (TyCon "Int"))))) ())
(DTypeSig false "framesHeld" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "framesHeld" () (EListLit (ELit (LString "This run is of the program built with every function a region site, where each function holds its stack frame until it returns: a program that loops through a function value or a method can run out of stack here and not when it is built plainly."))))
(DTypeSig false "profileOf" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Profile"))))))))))
(DFunDef false "profileOf" ((PVar "budget") (PVar "dir") (PVar "input") (PVar "plain") (PVar "binary") (PVar "arguments")) (ELet false (PVar "command") (EBinOp "::" (EVar "binary") (EVar "arguments")) (ELet false (PVar "census") (ELit (LString "MEDAKA_REGIONS_CENSUS=1")) (ELet false (PVar "counted") (ELam ((PVar "what")) (EApp (EApp (EVar "profileRun") (EVar "what")) (EVar "framesHeld"))) (ELet false (PVar "listed") (ELam ((PVar "what")) (ELam ((PVar "file")) (ELam ((PVar "rows")) (EApp (EApp (EApp (EApp (EVar "counted") (EVar "what")) (EListLit (EVar "census") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_REGIONS_SITES=")) (EApp (EVar "$core.display") (EApp (EVar "siteNames") (EVar "rows")))) (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))) (EVar "command"))))) (ELet false (PVar "opened") (ELam ((PVar "what")) (ELam ((PVar "file")) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "counted") (EVar "what")) (EListLit (ELit (LString "MEDAKA_REGIONS=1")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_REGIONS_SITES=")) (EApp (EVar "$core.display") (EApp (EVar "siteNames") (EVar "rows")))) (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))) (EVar "command"))) (ELam ((PVar "report")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "regions: opened "))) (EVar "report")) (EApp (EVar "Ok") (EVar "report")) (EApp (EVar "Err") (ELit (LString "the program opened no region under MEDAKA_REGIONS=1: it is linked with a collector that offers none (runtime/medaka_rt.c, \"regions\"), so there is nothing to place"))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "profileRun") (ELit (LString "its size"))) (EListLit)) (EListLit (EVar "census"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/size")))) (EBinOp "::" (EVar "plain") (EVar "arguments")))) (ELam ((PVar "alone")) (ELet false (PVar "unreported") (ELam ((PVar "what")) (EBinOp "++" (EBinOp "++" (ELit (LString "the program's run for ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " wrote no report under MEDAKA_REGIONS_CENSUS=1 (runtime/medaka_rt.c, \"regions\")")))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "programCounts") (EVar "alone")) (arm (PCon "Some" (PTuple PWild (PVar "size"))) () (EApp (EVar "Ok") (EVar "size"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "unreported") (ELit (LString "its size"))))))) (ELam ((PVar "heap")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "counted") (ELit (LString "the census"))) (EListLit (EVar "census"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/census")))) (EVar "command"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "programCounts") (EVar "first")) (arm (PCon "Some" (PTuple (PVar "bytes") PWild)) () (EApp (EVar "Ok") (EVar "bytes"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "unreported") (ELit (LString "the census"))))))) (ELam ((PVar "allocated")) (ELet false (PVar "asked") (EApp (EVar "limitsFor") (EVar "heap")) (ELet false (PVar "limits") (ERecordUpdate (EVar "asked") ((fa "lmBudget" (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "asked") "lmBudget")) (EVar "budget"))))) (ELet false (PVar "rows") (EApp (EVar "censusRows") (EVar "first")) (ELet false (PTuple (PVar "named") (PVar "unnamed")) (EApp (EApp (EVar "partition") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "&&" (EApp (EVar "functionNamed") (EFieldAccess (EVar "r") "crSite")) (EBinOp "<" (EApp (EVar "byteLength") (EFieldAccess (EVar "r") "crSite")) (EVar "nameBytes")))))) (EApp (EApp (EVar "eligibleSites") (EVar "limits")) (EVar "rows"))) (ELet false (PVar "eligible") (EApp (EApp (EVar "sitesWithin") (EVar "namesLimit")) (EVar "named")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "measuredExits") (ELam ((PVar "round")) (EApp (EApp (EVar "opened") (ELit (LString "the regions"))) (EBinOp "++" (EBinOp "++" (ELit (LString "regions")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "round")))) (ELit (LString "")))))) (EVar "eligible"))) (ELam ((PVar "measured")) (ELet false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "candidateSites") (EVar "limits")) (EVar "allocated")) (EFieldAccess (EVar "measured") "meExits")) (EVar "eligible")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settledSites") (ELam ((PVar "round")) (EApp (EApp (EVar "listed") (ELit (LString "the second census"))) (EBinOp "++" (EBinOp "++" (ELit (LString "listed")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "round")))) (ELit (LString "")))))) (ELam ((PVar "round") (PVar "level")) (EApp (EApp (EVar "listed") (ELit (LString "the census of the functions that fell short"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "short")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "round")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "level")))) (ELit (LString "")))))) (ELam ((PVar "round")) (EApp (EApp (EVar "opened") (ELit (LString "the placement"))) (EBinOp "++" (EBinOp "++" (ELit (LString "placed")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "round")))) (ELit (LString "")))))) (EVar "limits")) (EVar "allocated")) (EVar "candidates"))) (ELam ((PVar "settled")) (ELet false (PVar "sites") (EApp (EVar "reverse") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (ELet false PWild (EAnnot (EVar "a") (TyCon "PlacedSite")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PlacedSite")) (EApp (EApp (EMethodRef "compare") (EFieldAccess (EVar "a") "psHeld")) (EFieldAccess (EVar "b") "psHeld")))))) (EApp (EApp (EMethodRef "map") (EApp (EVar "placedSite") (EFieldAccess (EVar "settled") "stExits"))) (EFieldAccess (EVar "settled") "stSites")))) (EApp (EVar "Ok") (ERecordCreate "Profile" ((fa "pfPlacement" (ERecordCreate "Placement" ((fa "plProgram" (EVar "input")) (fa "plArguments" (EVar "arguments")) (fa "plAllocated" (EVar "allocated")) (fa "plHeap" (EVar "heap")) (fa "plBudget" (EFieldAccess (EVar "limits") "lmBudget")) (fa "plFloor" (EFieldAccess (EVar "limits") "lmFloor")) (fa "plSurvival" (EFieldAccess (EVar "limits") "lmSurvival")) (fa "plShare" (EFieldAccess (EVar "limits") "lmShare")) (fa "plSites" (EVar "sites"))))) (fa "pfCalled" (EApp (EMethodRef "length") (EVar "rows"))) (fa "pfEligible" (EBinOp "+" (EApp (EMethodRef "length") (EVar "eligible")) (EApp (EMethodRef "length") (EVar "unnamed")))) (fa "pfCandidates" (EApp (EMethodRef "length") (EVar "candidates"))) (fa "pfReentered" (EApp (EVar "namesOf") (EApp (EApp (EVar "reenteredSites") (EVar "limits")) (EVar "rows")))) (fa "pfUnmeasured" (EApp (EVar "namesOf") (EFieldAccess (EVar "measured") "meSkipped"))) (fa "pfUnnamed" (EApp (EVar "namesOf") (EVar "unnamed"))) (fa "pfUnclosed" (EApp (EVar "namesOf") (EFieldAccess (EVar "measured") "meUnclosed"))) (fa "pfShort" (EApp (EVar "namesOf") (EFieldAccess (EVar "settled") "stShort"))) (fa "pfRegions" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "sum") (PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EFieldAccess (EVar "settled") "stExits")) (arm (PCon "Some" (PVar "e")) () (EBinOp "+" (EDictApp "sum") (EFieldAccess (EVar "e") "seRegions"))) (arm (PCon "None") () (EDictApp "sum")))))) (ELit (LInt 0))) (EFieldAccess (EVar "settled") "stSites"))) (fa "pfAllocatedAgain" (EApp (EApp (EVar "optionOr") (EVar "allocated")) (EFieldAccess (EVar "settled") "stAllocated"))))))))))))))))))))))))))))))))
(DTypeSig false "measureRounds" (TyCon "Int"))
(DFunDef false "measureRounds" () (ELit (LInt 8)))
(DData Private "Measured" () ((variant "Measured" (ConNamed (field "meExits" (TyApp (TyCon "OrdMap") (TyCon "SiteExit"))) (field "meSkipped" (TyApp (TyCon "List") (TyCon "CensusRow"))) (field "meUnclosed" (TyApp (TyCon "List") (TyCon "CensusRow")))))) ())
(DTypeSig false "measuredExits" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Measured"))))))
(DFunDef false "measuredExits" ((PVar "opened") (PVar "eligible")) (EBlock (DoLet false true (PVar "measure") (ELam ((PVar "round")) (ELam ((PVar "sites")) (ELam ((PVar "known")) (ELam ((PVar "unclosed")) (EIf (EApp (EMethodRef "isEmpty") (EVar "sites")) (EApp (EVar "Ok") (ERecordCreate "Measured" ((fa "meExits" (EVar "known")) (fa "meSkipped" (EListLit)) (fa "meUnclosed" (EVar "unclosed"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "opened") (EVar "round")) (EVar "sites"))) (ELam ((PVar "report")) (ELet false (PVar "exits") (EApp (EVar "siteExits") (EVar "report")) (ELet false (PVar "lacking") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) () (EBinOp ">" (EFieldAccess (EVar "e") "seSkipped") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))) (ELet false (PVar "left") (EApp (EApp (EMethodRef "filter") (EVar "lacking")) (EVar "sites")) (ELet false (PVar "silent") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")))))) (EVar "sites")) (ELet false (PVar "known2") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "crSite")) (EVar "exits")) (arm (PCon "Some" (PVar "e")) ((GBool (EBinOp "==" (EFieldAccess (EVar "e") "seSkipped") (ELit (LInt 0))))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "r") "crSite")) (EVar "e")) (EVar "acc"))) (arm PWild () (EVar "acc")))))) (EVar "known")) (EVar "sites")) (ELet false (PVar "unclosed2") (EBinOp "++" (EVar "unclosed") (EVar "silent")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "left")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "left")) (EApp (EMethodRef "length") (EVar "sites")))) (EBinOp ">=" (EVar "round") (EVar "measureRounds"))) (EApp (EVar "Ok") (ERecordCreate "Measured" ((fa "meExits" (EVar "known2")) (fa "meSkipped" (EVar "left")) (fa "meUnclosed" (EVar "unclosed2"))))) (EApp (EApp (EApp (EApp (EVar "measure") (EBinOp "+" (EVar "round") (ELit (LInt 1)))) (EVar "left")) (EVar "known2")) (EVar "unclosed2"))))))))))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "measure") (ELit (LInt 1))) (EVar "eligible")) (EVar "omEmpty")) (EListLit)))))
(DTypeSig false "settleRounds" (TyCon "Int"))
(DFunDef false "settleRounds" () (ELit (LInt 8)))
(DData Private "Settled" () ((variant "Settled" (ConNamed (field "stSites" (TyApp (TyCon "List") (TyCon "CensusRow"))) (field "stExits" (TyApp (TyCon "OrdMap") (TyCon "SiteExit"))) (field "stAllocated" (TyApp (TyCon "Option") (TyCon "Int"))) (field "stShort" (TyApp (TyCon "List") (TyCon "CensusRow")))))) ())
(DTypeSig false "innerShort" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CensusRow"))))))))
(DFunDef false "innerShort" (PWild PWild (PList (PVar "one"))) (EApp (EVar "Ok") (EListLit (EVar "one"))))
(DFunDef false "innerShort" ((PVar "inside") (PVar "level") (PVar "short")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "inside") (EVar "level")) (EVar "short"))) (ELam ((PVar "census")) (ELet false (PVar "within") (EApp (EApp (EVar "omFromNames") (EApp (EVar "namesOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EBinOp "<" (EFieldAccess (EVar "r") "crOutermost") (EFieldAccess (EVar "r") "crBytes"))))) (EApp (EVar "censusRows") (EVar "census"))))) (EVar "omEmpty")) (ELet false (PVar "inner") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "crSite")) (EVar "within"))))) (EVar "short")) (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "inner")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "inner")) (EApp (EMethodRef "length") (EVar "short")))) (EApp (EVar "Ok") (EVar "short")) (EApp (EApp (EApp (EVar "innerShort") (EVar "inside")) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EVar "inner"))))))))
(DTypeSig false "settledSites" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))) (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))) (TyFun (TyCon "Limits") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CensusRow")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Settled"))))))))))
(DFunDef false "settledSites" ((PVar "listed") (PVar "inside") (PVar "opened") (PVar "limits") (PVar "allocated") (PVar "candidates")) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "rows")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "namesOf") (EVar "rows"))) (EVar "omEmpty")))) (DoLet false true (PVar "without") (ELam ((PVar "names")) (ELam ((PVar "rows")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (ELet false PWild (EAnnot (EVar "r") (TyCon "CensusRow")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "crSite")) (EVar "names")))))) (EVar "rows"))))) (DoLet false true (PVar "none") (ELam ((PVar "counted")) (ERecordCreate "Settled" ((fa "stSites" (EListLit)) (fa "stExits" (EVar "omEmpty")) (fa "stAllocated" (EVar "counted")) (fa "stShort" (EListLit)))))) (DoLet false true (PVar "settle") (ELam ((PVar "round")) (ELam ((PVar "pool")) (ELam ((PVar "again")) (EIf (EApp (EMethodRef "isEmpty") (EVar "pool")) (EApp (EVar "Ok") (EApp (EVar "none") (EVar "again"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "listed") (EVar "round")) (EVar "pool"))) (ELam ((PVar "census")) (ELet false (PVar "counted") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "programCounts") (EVar "census"))) (ELet false (PVar "chosen") (EApp (EApp (EApp (EApp (EVar "chosenSites") (EVar "limits")) (EVar "allocated")) (EApp (EVar "named") (EVar "pool"))) (EApp (EVar "censusRows") (EVar "census"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "chosen")) (EApp (EVar "Ok") (EApp (EVar "none") (EVar "counted"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "opened") (EVar "round")) (EVar "chosen"))) (ELam ((PVar "report")) (ELet false (PVar "exits") (EApp (EVar "siteExits") (EVar "report")) (ELet false (PVar "kept") (EApp (EApp (EApp (EApp (EVar "keptSites") (EVar "limits")) (EVar "allocated")) (EVar "exits")) (EVar "chosen")) (ELet false (PVar "short") (EApp (EApp (EVar "without") (EApp (EVar "named") (EVar "kept"))) (EVar "chosen")) (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "short")) (EBinOp ">=" (EVar "round") (EVar "settleRounds"))) (EApp (EVar "Ok") (ERecordCreate "Settled" ((fa "stSites" (EVar "kept")) (fa "stExits" (EVar "exits")) (fa "stAllocated" (EVar "counted")) (fa "stShort" (EVar "short"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "innerShort") (EApp (EVar "inside") (EVar "round"))) (ELit (LInt 1))) (EVar "short"))) (ELam ((PVar "dropped")) (EApp (EApp (EApp (EVar "settle") (EBinOp "+" (EVar "round") (ELit (LInt 1)))) (EApp (EApp (EVar "without") (EApp (EVar "named") (EVar "dropped"))) (EVar "pool"))) (EVar "counted")))))))))))))))))))) (DoExpr (EApp (EApp (EApp (EVar "settle") (ELit (LInt 1))) (EVar "candidates")) (EVar "None")))))
(DTypeSig true "profileLines" (TyFun (TyCon "Profile") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "profileLines" ((PVar "found") (PVar "path")) (EBlock (DoLet false false (PVar "p") (EFieldAccess (EVar "found") "pfPlacement")) (DoLet false false (PVar "n") (EVar "intToString")) (DoLet false true (PVar "column") (ELam ((PVar "width")) (ELam ((PVar "text")) (EApp (EApp (EApp (EVar "padLeft") (EVar "width")) (ELit (LChar " "))) (EVar "text"))))) (DoLet false false (PVar "siteLine") (ELam ((PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 14))) (EApp (EVar "n") (EFieldAccess (EVar "s") "psHeld"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 12))) (EApp (EVar "n") (EFieldAccess (EVar "s") "psCopied"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 10))) (EApp (EVar "n") (EFieldAccess (EVar "s") "psCalls"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 14))) (EApp (EVar "n") (EFieldAccess (EVar "s") "psLargest"))))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "psFunction"))) (ELit (LString "")))))) (DoLet false true (PVar "total") (ELam ((PVar "field")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "sum") (PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EBinOp "+" (EDictApp "sum") (EApp (EVar "field") (EVar "s")))))) (ELit (LInt 0))) (EFieldAccess (EVar "p") "plSites")))) (DoLet false false (PVar "held") (EApp (EVar "total") (ELam ((PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EFieldAccess (EVar "s") "psHeld"))))) (DoLet false false (PVar "copied") (EApp (EVar "total") (ELam ((PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EFieldAccess (EVar "s") "psCopied"))))) (DoLet false false (PVar "program") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "plProgram"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plAllocated")))) (ELit (LString " bytes allocated, in a heap that held "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plHeap")))) (ELit (LString " at most")))) (DoLet false false (PVar "functions") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "functions called: ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfCalled")))) (ELit (LString "; with calls of "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plFloor")))) (ELit (LString " bytes or more on average and never over "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plBudget")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfEligible")))) (ELit (LString "; of those, with regions that held "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plFloor")))) (ELit (LString " bytes or more each and "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plShare")))) (ELit (LString " thousandths of the program's bytes or more together, and copied out "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plSurvival")))) (ELit (LString " thousandths or less: "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfCandidates")))) (ELit (LString "; placed, as the ones that still do with the others open: "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EApp (EMethodRef "length") (EFieldAccess (EVar "p") "plSites"))))) (ELit (LString "")))) (DoLet false false (PVar "heading") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 14))) (ELit (LString "held"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 12))) (ELit (LString "copied"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 10))) (ELit (LString "calls"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "column") (ELit (LInt 14))) (ELit (LString "largest call"))))) (ELit (LString "  function")))) (DoLet false false (PVar "measured") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "with regions at these the program opened ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfRegions")))) (ELit (LString " regions, which held "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EVar "held")))) (ELit (LString " of the "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plAllocated")))) (ELit (LString " bytes it allocated ("))) (EApp (EVar "$core.display") (EApp (EVar "n") (EBinOp "/" (EBinOp "*" (EVar "held") (ELit (LInt 1000))) (EApp (EApp (EMethodRef "max") (EFieldAccess (EVar "p") "plAllocated")) (ELit (LInt 1))))))) (ELit (LString " thousandths) and copied "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EVar "copied")))) (ELit (LString " out")))) (DoLet false false (PVar "legend") (ELit (LString "held, copied: the bytes in the arenas of the function's regions, and those copied out when they closed; largest call: the most the collector handed one call"))) (DoLet false false (PVar "table") (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "p") "plSites")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no function is placed: none of those measured has regions that hold ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plShare")))) (ELit (LString " thousandths of the program's bytes and copy out "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plSurvival")))) (ELit (LString " thousandths or less of them")))) (EBinOp "::" (EVar "heading") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "siteLine")) (EFieldAccess (EVar "p") "plSites")) (EListLit (EVar "measured") (EVar "legend")))))) (DoLet false false (PVar "reentered") (EApp (EApp (EVar "leftOut") (ELit (LString "entered again inside a call of themselves"))) (EFieldAccess (EVar "found") "pfReentered"))) (DoLet false false (PVar "unmeasured") (EApp (EApp (EVar "leftOut") (ELit (LString "not measured, since 16 regions were open around some of their calls in each run that listed them"))) (EFieldAccess (EVar "found") "pfUnmeasured"))) (DoLet false false (PVar "unnamed") (EApp (EApp (EVar "leftOut") (EBinOp "++" (EBinOp "++" (ELit (LString "with a name no placement holds (a comma, a `*`, a tab, a space at an end, or ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EVar "nameBytes")))) (ELit (LString " bytes or more)")))) (EFieldAccess (EVar "found") "pfUnnamed"))) (DoLet false false (PVar "unclosed") (EApp (EApp (EVar "leftOut") (ELit (LString "with no region closed in the run: the program ended inside their calls, or did not call them there"))) (EFieldAccess (EVar "found") "pfUnclosed"))) (DoLet false false (PVar "unsettled") (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "found") "pfShort")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: the choice did not settle in ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EVar "settleRounds")))) (ELit (LString " rounds: the figures above are of a run that also had regions at these, which fell short there, and no function their calls cover was tried: "))) (EApp (EVar "$core.display") (EApp (EVar "firstFive") (EFieldAccess (EVar "found") "pfShort")))) (ELit (LString "")))))) (DoLet false false (PVar "drift") (EIf (EApp (EApp (EVar "differs") (EFieldAccess (EVar "p") "plAllocated")) (EFieldAccess (EVar "found") "pfAllocatedAgain")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "note: the runs differ: one allocated ")) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "p") "plAllocated")))) (ELit (LString " bytes and another "))) (EApp (EVar "$core.display") (EApp (EVar "n") (EFieldAccess (EVar "found") "pfAllocatedAgain")))) (ELit (LString "; the placement is of runs that do the same work")))) (EListLit))) (DoExpr (EBinOp "::" (EVar "program") (EBinOp "::" (EVar "functions") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "table") (EVar "reentered")) (EVar "unnamed")) (EVar "unmeasured")) (EVar "unclosed")) (EVar "unsettled")) (EVar "drift")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "wrote ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))))))
(DTypeSig false "firstFive" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstFive" ((PVar "names")) (EBlock (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "names")) (ELit (LInt 5))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "names")) (ELit (LInt 5)))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 5))) (EVar "names"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))
(DTypeSig false "leftOut" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "leftOut" (PWild (PList)) (EListLit))
(DFunDef false "leftOut" ((PVar "why") (PVar "names")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "left out, ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "firstFive") (EVar "names")))) (ELit (LString "")))))
(DTypeSig false "differs" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "differs" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "gap") (EIf (EBinOp ">" (EVar "a") (EVar "b")) (EBinOp "-" (EVar "a") (EVar "b")) (EBinOp "-" (EVar "b") (EVar "a")))) (DoExpr (EBinOp ">" (EBinOp "*" (EVar "gap") (ELit (LInt 20))) (EApp (EApp (EMethodRef "max") (EVar "a")) (EVar "b"))))))
(DTypeSig true "runRegions" (TyFun (TyFun (TyCon "ProfileBuild") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))) (TyFun (TyCon "Args") (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "runRegions" ((PVar "build") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "positionals") (arm (PList (PVar "input")) () (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refused") (EBinOp "++" (EBinOp "++" (ELit (LString "could not create a scratch directory: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "code") (EApp (EApp (EApp (EApp (EVar "profileIn") (EVar "build")) (EVar "a")) (EVar "dir")) (EVar "input"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "dir"))) (DoExpr (EVar "code")))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "usage: medaka regions <file.mdk> [-o <placement>] [--budget <bytes>] [--allow-internal] [-- <argument>...]")))) (DoExpr (ELit (LInt 1)))))))
(DTypeSig false "refused" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "refused" ((PVar "why")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka regions: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "profileIn" (TyFun (TyFun (TyCon "ProfileBuild") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))) (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))))
(DFunDef false "profileIn" ((PVar "build") (PVar "a") (PVar "dir") (PVar "input")) (EBlock (DoLet false false (PVar "plain") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/plain")))) (DoLet false false (PVar "binary") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/profile")))) (DoLet false false (PVar "path") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "placementPathFor") (EVar "input")))) (EApp (EApp (EVar "lastValue") (ELit (LString "-o"))) (EVar "a")))) (DoLet false false (PVar "built") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "build") (EVar "WithoutSites")) (EVar "input")) (EVar "plain"))) (ELam (PWild) (EApp (EApp (EApp (EVar "build") (EVar "EveryFunction")) (EVar "input")) (EVar "binary"))))) (DoExpr (EMatch (EApp (EApp (EVar "flagInt") (ELit (LString "--budget"))) (EVar "a")) (arm (PCon "Some" (PVar "bytes")) ((GBool (EBinOp "<" (EVar "bytes") (ELit (LInt 1))))) (EApp (EVar "refused") (ELit (LString "--budget: a number of bytes, 1 or more")))) (arm (PVar "budget") () (EMatch (EVar "built") (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "why"))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "profileOf") (EVar "budget")) (EVar "dir")) (EVar "input")) (EVar "plain")) (EVar "binary")) (EFieldAccess (EVar "a") "rest")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refused") (EVar "why"))) (arm (PCon "Ok" (PVar "found")) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "path")) (EApp (EVar "renderPlacement") (EFieldAccess (EVar "found") "pfPlacement"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refused") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PLit LUnit)) () (EBlock (DoExpr (EApp (EDictApp "println") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "profileLines") (EVar "found")) (EVar "path"))))) (DoExpr (ELit (LInt 0)))))))))))))))
