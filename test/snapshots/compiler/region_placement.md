# META
source_lines=338
stages=DESUGAR,MARK
# SOURCE
-- A program's region placement: the functions a profile of the program chose
-- as region sites (`medaka regions`, tools/regions_cmd.mdk), kept in a file
-- beside the program's entry, `<entry>.regions.toml`, which `medaka build`
-- reads.  The build hands the functions to its emitter as
-- `MEDAKA_REGION_FUNCTIONS`, each after `*`: a profile counts a function as
-- the optimising passes left it, and that is the function made a site
-- (ir/core_region_sites.mdk).  A region opens at a site only when the built
-- program runs under `MEDAKA_REGIONS=1` (runtime/medaka_rt.c, "regions"), so
-- a placement changes no program's output.  It does change its stack: a site
-- holds its function's frame until the call returns, regions on or off, and a
-- function that a loop enters again through a function value or a method
-- then holds one for each turn.  The profile places no function its runs saw
-- entered again; a placement written by hand is its writer's to keep off
-- such a loop.
--
-- The file is a build input written by a tool.  Its numbers are what the
-- profile measured, kept for a reader and for a later profile to be compared
-- with; the build reads the functions alone.  A site is named
-- `module.function`, and a local function lifted out of one
-- `module.function/symbol`.  A name whose module or function the program no
-- longer has makes no site, and the build says so (`unknownSites`): the file
-- is older than the program.  A function that is still there and that the
-- optimising passes no longer leave as a function is not seen; only a new
-- profile finds it.  A placement holds no site named by a generated symbol
-- (`symbolNamed`).
import frontend.ast.{Decl, declBinderNames}
import ir.core_region_sites.{everyFunction, regionFunctionsEnv}
import list.{drop, filterMap, indexed, take}
import string.{
  contains, endsWith, join, split, startsWith, stripPrefix, stripSuffix, trim
}
import support.manifest.{tomlQuoted}
import support.ordmap.{
  omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omLookup
}
import support.util.{envOr}
import int.{parse as parseInt}
import toml.{
  Toml(..), getArray, getInt, getString, parse, tableEntries, tableNames
}

-- A site of a placement, with what the profile measured of it.
public export data PlacedSite = PlacedSite {
  psFunction : String,
  -- its calls that were inside no other call of it
  psCalls : Int,
  -- the most one call allocated: a bound on what one region of it holds
  psLargest : Int,
  -- the bytes its regions' arenas held, and the bytes their exits copied out,
  -- in a run with regions at the placement's sites
  psHeld : Int,
  psCopied : Int,
} deriving (Eq, Debug)

-- A placement and the profile it was read from.
public export data Placement = Placement {
  plProgram : String,
  plArguments : List String,
  -- the bytes the program allocated, and the most its collector's heap
  -- held, in a run with no region
  plAllocated : Int,
  plHeap : Int,
  -- the limits the sites were chosen under (tools/regions_cmd.mdk)
  plBudget : Int,
  plFloor : Int,
  plSurvival : Int,
  plShare : Int,
  plSites : List PlacedSite,
} deriving (Eq, Debug)

-- The version of the file's layout this compiler writes and reads.
placementVersion : Int
placementVersion = 1

-- Where the placement of the program with the entry [input] is kept.
export
placementPathFor : String -> String
placementPathFor input =
  "\{optionOr input (stripSuffix ".mdk" input)}.regions.toml"

-- The text of the placement file.
export
renderPlacement : Placement -> String
renderPlacement p =
  let head = [
    "# Region sites chosen by `medaka regions` from runs of the program below.",
    "# `medaka build` makes each function below a region site; a region opens there",
    "# when the built program runs under MEDAKA_REGIONS=1.  Profile the program again",
    "# when what it allocates has changed.",
    "version = \{intToString placementVersion}",
    "program = \{tomlQuoted p.plProgram}",
    "arguments = [\{join ", " (map tomlQuoted p.plArguments)}]",
    "allocated = \{intToString p.plAllocated}",
    "heap = \{intToString p.plHeap}",
    "budget = \{intToString p.plBudget}",
    "floor = \{intToString p.plFloor}",
    "survival = \{intToString p.plSurvival}",
    "share = \{intToString p.plShare}",
  ]
  join "\n" (head ++ flatMap siteLines p.plSites) ++ "\n"

siteLines : PlacedSite -> List String
siteLines s = [
  "",
  "[[site]]",
  "function = \{tomlQuoted s.psFunction}",
  "calls = \{intToString s.psCalls}",
  "largest = \{intToString s.psLargest}",
  "held = \{intToString s.psHeld}",
  "copied = \{intToString s.psCopied}",
]

-- The keys of a placement outside its `[[site]]` tables, and those of one
-- such table.
fileKeys : List String
fileKeys = [
  "version",
  "program",
  "arguments",
  "allocated",
  "heap",
  "budget",
  "floor",
  "survival",
  "share",
]

siteKeys : List String
siteKeys = ["function", "calls", "largest", "held", "copied"]

keysOf : Toml -> List String
keysOf (Toml pairs) = map fst pairs

-- Whether [key], as `parse` qualifies it, is one a placement has: a key of
-- the file, or `site.<n>.<key>`, the key of its `n`-th `[[site]]`.
placementKey : String -> Bool
placementKey key = match split "." key
  [name] => elem name fileKeys
  ["site", place, name] => isSome (parseInt place) && elem name siteKeys
  _ => False

-- The placement the text [text] of the file [path] holds.  The file needs
-- its `version` and each site's `function`, and a number it lacks reads as
-- 0, so a file written by hand may hold those alone.  A table that is no
-- `[[site]]`, a `[[site]]` with no `function`, and a key that is none of a
-- placement's are refused: a misspelt one would otherwise be a placement
-- with a site fewer than its writer meant, and no word of it.
export
readPlacement : String -> String -> Result String Placement
readPlacement path text = do
  doc <- mapErr (why => "\{path}: not valid TOML: \{why}") (parse text)
  _ <- match getInt "version" doc
    Some v if v == placementVersion => Ok ()
    Some v =>
      Err
        "\{path}: version \{intToString v} of the placement file is not one this medaka reads (it reads \{intToString placementVersion}); profile the program again with `medaka regions`"
    None =>
      Err
        "\{path}: a placement says `version = \{intToString placementVersion}` before its sites, and this file has no such number"
  tables <- mapErr (why => "\{path}: \{why}") (tableNames text)
  _ <- match filter (name => not (siteTable name)) tables
    [] => Ok ()
    other :: _ =>
      Err
        "\{path}: the table `\{other}` is none of a placement's; a site is written `[[site]]`, with two brackets, once for each function"
  _ <- match filter (key => not (placementKey key)) (keysOf doc)
    [] => Ok ()
    other :: _ =>
      Err
        "\{path}: `\{other}` is no key of a placement; a site is a `[[site]]` table with its `function`, and the file's other keys are \{join ", " fileKeys}"
  entries <- mapErr (why => "\{path}: \{why}") (tableEntries "site" doc)
  -- A `[[site]]` with no key after the last that has one is no entry.
  _ <- if length tables > length entries then
    Err
      "\{path}: [[site]] #\{intToString (length entries + 1)} has no `function`, the name of the function to make a region site"
  else
    Ok ()
  sites <- traverse (placedSite path) (indexed entries)
  let number key = optionOr 0 (getInt key doc)
  Ok Placement {
    plProgram = optionOr "" (getString "program" doc),
    plArguments = optionOr [] (getArray "arguments" doc),
    plAllocated = number "allocated",
    plHeap = number "heap",
    plBudget = number "budget",
    plFloor = number "floor",
    plSurvival = number "survival",
    plShare = number "share",
    plSites = sites,
  }

-- Whether [name] is how `tableNames` names one `[[site]]` table.
siteTable : String -> Bool
siteTable name = match stripPrefix "site." name
  Some place => isSome (parseInt place)
  None => False

-- Whether [name] can stand in `MEDAKA_REGION_FUNCTIONS`, and in the list a
-- run is handed (`MEDAKA_REGIONS_SITES`), as one function's name: the names
-- there are parted by commas, the build trims each, and `*` chooses every
-- function.  A space inside a name stands, as a module's name has one whose
-- file's has.
export
functionNamed : String -> Bool
functionNamed name =
  name /= ""
    && trim name == name
    && not (any (part => contains part name) [",", "*", "\t", "\n", "\r"])

-- The site of the `[[site]]` table [entry], the one after [before] others.
placedSite : String -> (Int, Toml) -> Result String PlacedSite
placedSite path (before, entry) =
  let place = "\{path}: [[site]] #\{intToString (before + 1)}"
  match getString "function" entry
    Some name if functionNamed name =>
      let number key = optionOr 0 (getInt key entry)
      Ok PlacedSite {
        psFunction = name,
        psCalls = number "calls",
        psLargest = number "largest",
        psHeld = number "held",
        psCopied = number "copied",
      }
    Some name =>
      Err
        "\{place}: `function` is one function's name, as `module.function`, and \{debug name} is empty, holds a comma, a `*`, a tab or a line's end, or begins or ends with a space"
    None =>
      Err
        "\{place} has no `function` that is a string, the name of the function to make a region site"

-- What `MEDAKA_REGION_FUNCTIONS` is for a build with the placement [p]: its
-- functions, each as the optimising passes left it.
export
regionFunctionsOf : Placement -> String
regionFunctionsOf p =
  join "," (map ((s : PlacedSite) => everyFunction ++ s.psFunction) p.plSites)

-- What a build was asked about its region sites.
public export data RegionAsk =
  -- the placement beside the entry when there is one
  | RegionsByDefault
  -- the placement in this file
  | RegionsFrom String
  -- no site
  | RegionsNone

-- What a build of the entry [input] hands its emitter as
-- `MEDAKA_REGION_FUNCTIONS`, or `None` to hand on what its own environment
-- holds.  A value already in the environment stands before the file beside
-- the entry: it is how a test and a profile's own build name their sites.
export
regionFunctionsFor : RegionAsk -> String -> <IO> Result String (Option String)
regionFunctionsFor RegionsNone _ = Ok (Some "")
regionFunctionsFor (RegionsFrom path) _ = match readFile path
  Err why => Err "\{path}: \{why}"
  Ok text => map (p => Some (regionFunctionsOf p)) (readPlacement path text)
regionFunctionsFor RegionsByDefault input =
  let path = placementPathFor input
  if envOr regionFunctionsEnv "" /= "" || not (fileExists path) then
    Ok None
  else
    regionFunctionsFor (RegionsFrom path) input

-- The names of [asked], as `MEDAKA_REGION_FUNCTIONS` lists them, that name
-- no function of the modules [mods], each a module's name and declarations.
-- A function's name is `module.function`, and `module.function/symbol` for a
-- local function lifted out of it (`ir.core_region_sites.siteName`), so a
-- name is known when one `.` of it parts a module of the program from a
-- top-level function of that module.  A module's name may itself hold a `.`
-- or a `/`, as an entry's does whose file's name is no module's, so each `.`
-- is tried.  A name with no module is no function's.  A name `symbolNamed`
-- is not judged.
export
unknownSites : List String -> List (String, List Decl) -> List String
unknownSites asked mods =
  let names =
    filter
      (name => name /= "" && not (symbolNamed name))
      (map (name => optionOr name (stripPrefix everyFunction name)) asked)
  let byModule = omFromPairs mods omEmpty
  -- each way to read a name as a function of one of the modules
  let readings name =
    let parts = split "." name
    filterMap
      (at =>
        let mid = join "." (take at parts)
        if omHasKey mid byModule then
          Some (mid, written (join "." (drop at parts)))
        else
          None)
      [1..=length parts - 1]
  -- the functions of each module a name may be of
  let functions =
    fold
      (acc name =>
        fold
          (seen (mid, _) => match (omHasKey mid seen, omLookup mid byModule)
            (False, Some decls) =>
              omInsert
                mid
                (omFromNames (flatMap declBinderNames decls) omEmpty)
                seen
            _ => seen)
          acc
          (readings name))
      omEmpty
      names
  let known name =
    any
      ((mid, named) => option False (omHasKey named) (omLookup mid functions))
      (readings name)
  filter (name => not (known name)) names

-- What to do about the name [name] that `unknownSites` gave.
export
unknownSiteHelp : String -> String
unknownSiteHelp name =
  if not (contains "." name) || startsWith "." name || endsWith "." name then
    "a function is named with its module, as `module.function`"
  else if startsWith "/" name then
    "its module is named by its file's path: the placement is older than the program, or was written with the file elsewhere; `medaka regions` writes a new one"
  else
    "the placement is older than the program; `medaka regions` writes a new one"

-- A site named by its symbol and not by a function of the source: one the
-- compiler generated with no function to name it after (a method's copy for
-- one type).  No name of the source holds a `$`.  Such a name changes with
-- the program around it, so a placement holds none.
export
symbolNamed : String -> Bool
symbolNamed name = contains "$" (written name)

-- The function a site's name is of: all of the name, or what is before the
-- `/` of a local function lifted out of it.
written : String -> String
written name = match split "/" name
  first :: _ => first
  [] => name
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "declBinderNames" false))))
(DUse false (UseGroup ("ir" "core_region_sites") ((mem "everyFunction" false) (mem "regionFunctionsEnv" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "indexed" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "tomlQuoted" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("int") ((mem "parse" false "parseInt"))))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "getArray" false) (mem "getInt" false) (mem "getString" false) (mem "parse" false) (mem "tableEntries" false) (mem "tableNames" false))))
(DData Public "PlacedSite" () ((variant "PlacedSite" (ConNamed (field "psFunction" (TyCon "String")) (field "psCalls" (TyCon "Int")) (field "psLargest" (TyCon "Int")) (field "psHeld" (TyCon "Int")) (field "psCopied" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PlacedSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PlacedSite" ((rf "psFunction" (PVar "$der$a0")) (rf "psCalls" (PVar "$der$a1")) (rf "psLargest" (PVar "$der$a2")) (rf "psHeld" (PVar "$der$a3")) (rf "psCopied" (PVar "$der$a4"))) false) (PRec "PlacedSite" ((rf "psFunction" (PVar "$der$b0")) (rf "psCalls" (PVar "$der$b1")) (rf "psLargest" (PVar "$der$b2")) (rf "psHeld" (PVar "$der$b3")) (rf "psCopied" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "PlacedSite")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PlacedSite" ((rf "psFunction" (PVar "$der$a0")) (rf "psCalls" (PVar "$der$a1")) (rf "psLargest" (PVar "$der$a2")) (rf "psHeld" (PVar "$der$a3")) (rf "psCopied" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PlacedSite {")) (ELit (LString " psFunction = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", psCalls = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", psLargest = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", psHeld = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", psCopied = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "Placement" () ((variant "Placement" (ConNamed (field "plProgram" (TyCon "String")) (field "plArguments" (TyApp (TyCon "List") (TyCon "String"))) (field "plAllocated" (TyCon "Int")) (field "plHeap" (TyCon "Int")) (field "plBudget" (TyCon "Int")) (field "plFloor" (TyCon "Int")) (field "plSurvival" (TyCon "Int")) (field "plShare" (TyCon "Int")) (field "plSites" (TyApp (TyCon "List") (TyCon "PlacedSite")))))) ())
(DImpl true "Eq" ((TyCon "Placement")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Placement" ((rf "plProgram" (PVar "$der$a0")) (rf "plArguments" (PVar "$der$a1")) (rf "plAllocated" (PVar "$der$a2")) (rf "plHeap" (PVar "$der$a3")) (rf "plBudget" (PVar "$der$a4")) (rf "plFloor" (PVar "$der$a5")) (rf "plSurvival" (PVar "$der$a6")) (rf "plShare" (PVar "$der$a7")) (rf "plSites" (PVar "$der$a8"))) false) (PRec "Placement" ((rf "plProgram" (PVar "$der$b0")) (rf "plArguments" (PVar "$der$b1")) (rf "plAllocated" (PVar "$der$b2")) (rf "plHeap" (PVar "$der$b3")) (rf "plBudget" (PVar "$der$b4")) (rf "plFloor" (PVar "$der$b5")) (rf "plSurvival" (PVar "$der$b6")) (rf "plShare" (PVar "$der$b7")) (rf "plSites" (PVar "$der$b8"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))))))))
(DImpl true "Debug" ((TyCon "Placement")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Placement" ((rf "plProgram" (PVar "$der$a0")) (rf "plArguments" (PVar "$der$a1")) (rf "plAllocated" (PVar "$der$a2")) (rf "plHeap" (PVar "$der$a3")) (rf "plBudget" (PVar "$der$a4")) (rf "plFloor" (PVar "$der$a5")) (rf "plSurvival" (PVar "$der$a6")) (rf "plShare" (PVar "$der$a7")) (rf "plSites" (PVar "$der$a8"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Placement {")) (ELit (LString " plProgram = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", plArguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", plAllocated = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", plHeap = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", plBudget = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", plFloor = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", plSurvival = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", plShare = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", plSites = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString " }"))))))))
(DTypeSig false "placementVersion" (TyCon "Int"))
(DFunDef false "placementVersion" () (ELit (LInt 1)))
(DTypeSig true "placementPathFor" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "placementPathFor" ((PVar "input")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "input")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "input"))))) (ELit (LString ".regions.toml"))))
(DTypeSig true "renderPlacement" (TyFun (TyCon "Placement") (TyCon "String")))
(DFunDef false "renderPlacement" ((PVar "p")) (EBlock (DoLet false false (PVar "head") (EListLit (ELit (LString "# Region sites chosen by `medaka regions` from runs of the program below.")) (ELit (LString "# `medaka build` makes each function below a region site; a region opens there")) (ELit (LString "# when the built program runs under MEDAKA_REGIONS=1.  Profile the program again")) (ELit (LString "# when what it allocates has changed.")) (EBinOp "++" (EBinOp "++" (ELit (LString "version = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "placementVersion")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "program = ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EFieldAccess (EVar "p") "plProgram")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "arguments = [")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "tomlQuoted")) (EFieldAccess (EVar "p") "plArguments"))))) (ELit (LString "]"))) (EBinOp "++" (EBinOp "++" (ELit (LString "allocated = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plAllocated")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "heap = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plHeap")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "budget = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plBudget")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "floor = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plFloor")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "survival = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plSurvival")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "share = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plShare")))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EVar "head") (EApp (EApp (EVar "flatMap") (EVar "siteLines")) (EFieldAccess (EVar "p") "plSites")))) (ELit (LString "\n"))))))
(DTypeSig false "siteLines" (TyFun (TyCon "PlacedSite") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "siteLines" ((PVar "s")) (EListLit (ELit (LString "")) (ELit (LString "[[site]]")) (EBinOp "++" (EBinOp "++" (ELit (LString "function = ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EFieldAccess (EVar "s") "psFunction")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "calls = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "psCalls")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "largest = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "psLargest")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "held = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "psHeld")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "copied = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "psCopied")))) (ELit (LString "")))))
(DTypeSig false "fileKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "fileKeys" () (EListLit (ELit (LString "version")) (ELit (LString "program")) (ELit (LString "arguments")) (ELit (LString "allocated")) (ELit (LString "heap")) (ELit (LString "budget")) (ELit (LString "floor")) (ELit (LString "survival")) (ELit (LString "share"))))
(DTypeSig false "siteKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "siteKeys" () (EListLit (ELit (LString "function")) (ELit (LString "calls")) (ELit (LString "largest")) (ELit (LString "held")) (ELit (LString "copied"))))
(DTypeSig false "keysOf" (TyFun (TyCon "Toml") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "keysOf" ((PCon "Toml" (PVar "pairs"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "pairs")))
(DTypeSig false "placementKey" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "placementKey" ((PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "key")) (arm (PList (PVar "name")) () (EApp (EApp (EVar "elem") (EVar "name")) (EVar "fileKeys"))) (arm (PList (PLit (LString "site")) (PVar "place") (PVar "name")) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "place"))) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "siteKeys")))) (arm PWild () (EVar "False"))))
(DTypeSig true "readPlacement" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Placement")))))
(DFunDef false "readPlacement" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid TOML: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "parse") (EVar "text")))) (ELam ((PVar "doc")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "getInt") (ELit (LString "version"))) (EVar "doc")) (arm (PCon "Some" (PVar "v")) ((GBool (EBinOp "==" (EVar "v") (EVar "placementVersion")))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": version "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "v")))) (ELit (LString " of the placement file is not one this medaka reads (it reads "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "placementVersion")))) (ELit (LString "); profile the program again with `medaka regions`"))))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": a placement says `version = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "placementVersion")))) (ELit (LString "` before its sites, and this file has no such number"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "tableNames") (EVar "text")))) (ELam ((PVar "tables")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "siteTable") (EVar "name"))))) (EVar "tables")) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "other") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": the table `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "` is none of a placement's; a site is written `[[site]]`, with two brackets, once for each function"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EApp (EVar "not") (EApp (EVar "placementKey") (EVar "key"))))) (EApp (EVar "keysOf") (EVar "doc"))) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "other") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "` is no key of a placement; a site is a `[[site]]` table with its `function`, and the file's other keys are "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "fileKeys")))) (ELit (LString ""))))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "site"))) (EVar "doc")))) (ELam ((PVar "entries")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "tables")) (EApp (EVar "length") (EVar "entries"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": [[site]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EApp (EVar "length") (EVar "entries")) (ELit (LInt 1)))))) (ELit (LString " has no `function`, the name of the function to make a region site")))) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EApp (EVar "placedSite") (EVar "path"))) (EApp (EVar "indexed") (EVar "entries")))) (ELam ((PVar "sites")) (ELet false (PVar "number") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "getInt") (EVar "key")) (EVar "doc")))) (EApp (EVar "Ok") (ERecordCreate "Placement" ((fa "plProgram" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "getString") (ELit (LString "program"))) (EVar "doc")))) (fa "plArguments" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "getArray") (ELit (LString "arguments"))) (EVar "doc")))) (fa "plAllocated" (EApp (EVar "number") (ELit (LString "allocated")))) (fa "plHeap" (EApp (EVar "number") (ELit (LString "heap")))) (fa "plBudget" (EApp (EVar "number") (ELit (LString "budget")))) (fa "plFloor" (EApp (EVar "number") (ELit (LString "floor")))) (fa "plSurvival" (EApp (EVar "number") (ELit (LString "survival")))) (fa "plShare" (EApp (EVar "number") (ELit (LString "share")))) (fa "plSites" (EVar "sites")))))))))))))))))))))))
(DTypeSig false "siteTable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "siteTable" ((PVar "name")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "site."))) (EVar "name")) (arm (PCon "Some" (PVar "place")) () (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "place")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "functionNamed" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "functionNamed" ((PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "trim") (EVar "name")) (EVar "name"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "part")) (EApp (EApp (EVar "contains") (EVar "part")) (EVar "name")))) (EListLit (ELit (LString ",")) (ELit (LString "*")) (ELit (LString "\t")) (ELit (LString "\n")) (ELit (LString "\r")))))))
(DTypeSig false "placedSite" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Toml")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PlacedSite")))))
(DFunDef false "placedSite" ((PVar "path") (PTuple (PVar "before") (PVar "entry"))) (EBlock (DoLet false false (PVar "place") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": [[site]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "before") (ELit (LInt 1)))))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "getString") (ELit (LString "function"))) (EVar "entry")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "functionNamed") (EVar "name")))) (EBlock (DoLet false true (PVar "number") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "getInt") (EVar "key")) (EVar "entry"))))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "PlacedSite" ((fa "psFunction" (EVar "name")) (fa "psCalls" (EApp (EVar "number") (ELit (LString "calls")))) (fa "psLargest" (EApp (EVar "number") (ELit (LString "largest")))) (fa "psHeld" (EApp (EVar "number") (ELit (LString "held")))) (fa "psCopied" (EApp (EVar "number") (ELit (LString "copied")))))))))) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ": `function` is one function's name, as `module.function`, and "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "name")))) (ELit (LString " is empty, holds a comma, a `*`, a tab or a line's end, or begins or ends with a space"))))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " has no `function` that is a string, the name of the function to make a region site")))))))))
(DTypeSig true "regionFunctionsOf" (TyFun (TyCon "Placement") (TyCon "String")))
(DFunDef false "regionFunctionsOf" ((PVar "p")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EBinOp "++" (EVar "everyFunction") (EFieldAccess (EVar "s") "psFunction"))))) (EFieldAccess (EVar "p") "plSites"))))
(DData Public "RegionAsk" () ((variant "RegionsByDefault" (ConPos)) (variant "RegionsFrom" (ConPos (TyCon "String"))) (variant "RegionsNone" (ConPos))) ())
(DTypeSig true "regionFunctionsFor" (TyFun (TyCon "RegionAsk") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "regionFunctionsFor" ((PCon "RegionsNone") PWild) (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "")))))
(DFunDef false "regionFunctionsFor" ((PCon "RegionsFrom" (PVar "path")) PWild) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "Some") (EApp (EVar "regionFunctionsOf") (EVar "p"))))) (EApp (EApp (EVar "readPlacement") (EVar "path")) (EVar "text"))))))
(DFunDef false "regionFunctionsFor" ((PCon "RegionsByDefault") (PVar "input")) (EBlock (DoLet false false (PVar "path") (EApp (EVar "placementPathFor") (EVar "input"))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "regionFunctionsEnv")) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "regionFunctionsFor") (EApp (EVar "RegionsFrom") (EVar "path"))) (EVar "input"))))))
(DTypeSig true "unknownSites" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unknownSites" ((PVar "asked") (PVar "mods")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "symbolNamed") (EVar "name")))))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EVar "everyFunction")) (EVar "name"))))) (EVar "asked")))) (DoLet false false (PVar "byModule") (EApp (EApp (EVar "omFromPairs") (EVar "mods")) (EVar "omEmpty"))) (DoLet false true (PVar "readings") (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "parts") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "name"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "at")) (EBlock (DoLet false false (PVar "mid") (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EVar "take") (EVar "at")) (EVar "parts")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "byModule")) (EApp (EVar "Some") (ETuple (EVar "mid") (EApp (EVar "written") (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EVar "drop") (EVar "at")) (EVar "parts")))))) (EVar "None")))))) (ERangeList (ELit (LInt 1)) (EBinOp "-" (EApp (EVar "length") (EVar "parts")) (ELit (LInt 1))) true)))))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "seen") (PTuple (PVar "mid") PWild)) (EMatch (ETuple (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "seen")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "byModule"))) (arm (PTuple (PCon "False") (PCon "Some" (PVar "decls"))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "declBinderNames")) (EVar "decls"))) (EVar "omEmpty"))) (EVar "seen"))) (arm PWild () (EVar "seen"))))) (EVar "acc")) (EApp (EVar "readings") (EVar "name"))))) (EVar "omEmpty")) (EVar "names"))) (DoLet false true (PVar "known") (ELam ((PVar "name")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "mid") (PVar "named"))) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "omHasKey") (EVar "named"))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "functions"))))) (EApp (EVar "readings") (EVar "name"))))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "known") (EVar "name"))))) (EVar "names")))))
(DTypeSig true "unknownSiteHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unknownSiteHelp" ((PVar "name")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "endsWith") (ELit (LString "."))) (EVar "name"))) (ELit (LString "a function is named with its module, as `module.function`")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "name")) (ELit (LString "its module is named by its file's path: the placement is older than the program, or was written with the file elsewhere; `medaka regions` writes a new one")) (ELit (LString "the placement is older than the program; `medaka regions` writes a new one")))))
(DTypeSig true "symbolNamed" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "symbolNamed" ((PVar "name")) (EApp (EApp (EVar "contains") (ELit (LString "$"))) (EApp (EVar "written") (EVar "name"))))
(DTypeSig false "written" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "written" ((PVar "name")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "name")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EVar "name"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "declBinderNames" false))))
(DUse false (UseGroup ("ir" "core_region_sites") ((mem "everyFunction" false) (mem "regionFunctionsEnv" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "indexed" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "tomlQuoted" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("int") ((mem "parse" false "parseInt"))))
(DUse false (UseGroup ("toml") ((mem "Toml" true) (mem "getArray" false) (mem "getInt" false) (mem "getString" false) (mem "parse" false) (mem "tableEntries" false) (mem "tableNames" false))))
(DData Public "PlacedSite" () ((variant "PlacedSite" (ConNamed (field "psFunction" (TyCon "String")) (field "psCalls" (TyCon "Int")) (field "psLargest" (TyCon "Int")) (field "psHeld" (TyCon "Int")) (field "psCopied" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PlacedSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PlacedSite" ((rf "psFunction" (PVar "$der$a0")) (rf "psCalls" (PVar "$der$a1")) (rf "psLargest" (PVar "$der$a2")) (rf "psHeld" (PVar "$der$a3")) (rf "psCopied" (PVar "$der$a4"))) false) (PRec "PlacedSite" ((rf "psFunction" (PVar "$der$b0")) (rf "psCalls" (PVar "$der$b1")) (rf "psLargest" (PVar "$der$b2")) (rf "psHeld" (PVar "$der$b3")) (rf "psCopied" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "PlacedSite")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PlacedSite" ((rf "psFunction" (PVar "$der$a0")) (rf "psCalls" (PVar "$der$a1")) (rf "psLargest" (PVar "$der$a2")) (rf "psHeld" (PVar "$der$a3")) (rf "psCopied" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PlacedSite {")) (ELit (LString " psFunction = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", psCalls = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", psLargest = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", psHeld = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", psCopied = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "Placement" () ((variant "Placement" (ConNamed (field "plProgram" (TyCon "String")) (field "plArguments" (TyApp (TyCon "List") (TyCon "String"))) (field "plAllocated" (TyCon "Int")) (field "plHeap" (TyCon "Int")) (field "plBudget" (TyCon "Int")) (field "plFloor" (TyCon "Int")) (field "plSurvival" (TyCon "Int")) (field "plShare" (TyCon "Int")) (field "plSites" (TyApp (TyCon "List") (TyCon "PlacedSite")))))) ())
(DImpl true "Eq" ((TyCon "Placement")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Placement" ((rf "plProgram" (PVar "$der$a0")) (rf "plArguments" (PVar "$der$a1")) (rf "plAllocated" (PVar "$der$a2")) (rf "plHeap" (PVar "$der$a3")) (rf "plBudget" (PVar "$der$a4")) (rf "plFloor" (PVar "$der$a5")) (rf "plSurvival" (PVar "$der$a6")) (rf "plShare" (PVar "$der$a7")) (rf "plSites" (PVar "$der$a8"))) false) (PRec "Placement" ((rf "plProgram" (PVar "$der$b0")) (rf "plArguments" (PVar "$der$b1")) (rf "plAllocated" (PVar "$der$b2")) (rf "plHeap" (PVar "$der$b3")) (rf "plBudget" (PVar "$der$b4")) (rf "plFloor" (PVar "$der$b5")) (rf "plSurvival" (PVar "$der$b6")) (rf "plShare" (PVar "$der$b7")) (rf "plSites" (PVar "$der$b8"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))))))))
(DImpl true "Debug" ((TyCon "Placement")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Placement" ((rf "plProgram" (PVar "$der$a0")) (rf "plArguments" (PVar "$der$a1")) (rf "plAllocated" (PVar "$der$a2")) (rf "plHeap" (PVar "$der$a3")) (rf "plBudget" (PVar "$der$a4")) (rf "plFloor" (PVar "$der$a5")) (rf "plSurvival" (PVar "$der$a6")) (rf "plShare" (PVar "$der$a7")) (rf "plSites" (PVar "$der$a8"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Placement {")) (ELit (LString " plProgram = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", plArguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", plAllocated = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", plHeap = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", plBudget = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", plFloor = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", plSurvival = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", plShare = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", plSites = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString " }"))))))))
(DTypeSig false "placementVersion" (TyCon "Int"))
(DFunDef false "placementVersion" () (ELit (LInt 1)))
(DTypeSig true "placementPathFor" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "placementPathFor" ((PVar "input")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "input")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "input"))))) (ELit (LString ".regions.toml"))))
(DTypeSig true "renderPlacement" (TyFun (TyCon "Placement") (TyCon "String")))
(DFunDef false "renderPlacement" ((PVar "p")) (EBlock (DoLet false false (PVar "head") (EListLit (ELit (LString "# Region sites chosen by `medaka regions` from runs of the program below.")) (ELit (LString "# `medaka build` makes each function below a region site; a region opens there")) (ELit (LString "# when the built program runs under MEDAKA_REGIONS=1.  Profile the program again")) (ELit (LString "# when what it allocates has changed.")) (EBinOp "++" (EBinOp "++" (ELit (LString "version = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "placementVersion")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "program = ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EFieldAccess (EVar "p") "plProgram")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "arguments = [")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "tomlQuoted")) (EFieldAccess (EVar "p") "plArguments"))))) (ELit (LString "]"))) (EBinOp "++" (EBinOp "++" (ELit (LString "allocated = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plAllocated")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "heap = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plHeap")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "budget = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plBudget")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "floor = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plFloor")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "survival = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plSurvival")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "share = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "p") "plShare")))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EVar "head") (EApp (EApp (EDictApp "flatMap") (EVar "siteLines")) (EFieldAccess (EVar "p") "plSites")))) (ELit (LString "\n"))))))
(DTypeSig false "siteLines" (TyFun (TyCon "PlacedSite") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "siteLines" ((PVar "s")) (EListLit (ELit (LString "")) (ELit (LString "[[site]]")) (EBinOp "++" (EBinOp "++" (ELit (LString "function = ")) (EApp (EVar "$core.display") (EApp (EVar "tomlQuoted") (EFieldAccess (EVar "s") "psFunction")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "calls = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "psCalls")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "largest = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "psLargest")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "held = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "psHeld")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "copied = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "psCopied")))) (ELit (LString "")))))
(DTypeSig false "fileKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "fileKeys" () (EListLit (ELit (LString "version")) (ELit (LString "program")) (ELit (LString "arguments")) (ELit (LString "allocated")) (ELit (LString "heap")) (ELit (LString "budget")) (ELit (LString "floor")) (ELit (LString "survival")) (ELit (LString "share"))))
(DTypeSig false "siteKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "siteKeys" () (EListLit (ELit (LString "function")) (ELit (LString "calls")) (ELit (LString "largest")) (ELit (LString "held")) (ELit (LString "copied"))))
(DTypeSig false "keysOf" (TyFun (TyCon "Toml") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "keysOf" ((PCon "Toml" (PVar "pairs"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "pairs")))
(DTypeSig false "placementKey" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "placementKey" ((PVar "key")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "key")) (arm (PList (PVar "name")) () (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "fileKeys"))) (arm (PList (PLit (LString "site")) (PVar "place") (PVar "name")) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "place"))) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "siteKeys")))) (arm PWild () (EVar "False"))))
(DTypeSig true "readPlacement" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Placement")))))
(DFunDef false "readPlacement" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid TOML: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "parse") (EVar "text")))) (ELam ((PVar "doc")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "getInt") (ELit (LString "version"))) (EVar "doc")) (arm (PCon "Some" (PVar "v")) ((GBool (EBinOp "==" (EVar "v") (EVar "placementVersion")))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": version "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "v")))) (ELit (LString " of the placement file is not one this medaka reads (it reads "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "placementVersion")))) (ELit (LString "); profile the program again with `medaka regions`"))))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": a placement says `version = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "placementVersion")))) (ELit (LString "` before its sites, and this file has no such number"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "tableNames") (EVar "text")))) (ELam ((PVar "tables")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "siteTable") (EVar "name"))))) (EVar "tables")) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "other") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": the table `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "` is none of a placement's; a site is written `[[site]]`, with two brackets, once for each function"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EApp (EVar "not") (EApp (EVar "placementKey") (EVar "key"))))) (EApp (EVar "keysOf") (EVar "doc"))) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "other") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "` is no key of a placement; a site is a `[[site]]` table with its `function`, and the file's other keys are "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "fileKeys")))) (ELit (LString ""))))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EApp (EVar "tableEntries") (ELit (LString "site"))) (EVar "doc")))) (ELam ((PVar "entries")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "tables")) (EApp (EMethodRef "length") (EVar "entries"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": [[site]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EApp (EMethodRef "length") (EVar "entries")) (ELit (LInt 1)))))) (ELit (LString " has no `function`, the name of the function to make a region site")))) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EApp (EVar "placedSite") (EVar "path"))) (EApp (EVar "indexed") (EVar "entries")))) (ELam ((PVar "sites")) (ELet false (PVar "number") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "getInt") (EVar "key")) (EVar "doc")))) (EApp (EVar "Ok") (ERecordCreate "Placement" ((fa "plProgram" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "getString") (ELit (LString "program"))) (EVar "doc")))) (fa "plArguments" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "getArray") (ELit (LString "arguments"))) (EVar "doc")))) (fa "plAllocated" (EApp (EVar "number") (ELit (LString "allocated")))) (fa "plHeap" (EApp (EVar "number") (ELit (LString "heap")))) (fa "plBudget" (EApp (EVar "number") (ELit (LString "budget")))) (fa "plFloor" (EApp (EVar "number") (ELit (LString "floor")))) (fa "plSurvival" (EApp (EVar "number") (ELit (LString "survival")))) (fa "plShare" (EApp (EVar "number") (ELit (LString "share")))) (fa "plSites" (EVar "sites")))))))))))))))))))))))
(DTypeSig false "siteTable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "siteTable" ((PVar "name")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "site."))) (EVar "name")) (arm (PCon "Some" (PVar "place")) () (EApp (EVar "isSome") (EApp (EVar "parseInt") (EVar "place")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "functionNamed" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "functionNamed" ((PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "trim") (EVar "name")) (EVar "name"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "part")) (EApp (EApp (EVar "contains") (EVar "part")) (EVar "name")))) (EListLit (ELit (LString ",")) (ELit (LString "*")) (ELit (LString "\t")) (ELit (LString "\n")) (ELit (LString "\r")))))))
(DTypeSig false "placedSite" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Toml")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PlacedSite")))))
(DFunDef false "placedSite" ((PVar "path") (PTuple (PVar "before") (PVar "entry"))) (EBlock (DoLet false false (PVar "place") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": [[site]] #"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "before") (ELit (LInt 1)))))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "getString") (ELit (LString "function"))) (EVar "entry")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "functionNamed") (EVar "name")))) (EBlock (DoLet false true (PVar "number") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "getInt") (EVar "key")) (EVar "entry"))))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "PlacedSite" ((fa "psFunction" (EVar "name")) (fa "psCalls" (EApp (EVar "number") (ELit (LString "calls")))) (fa "psLargest" (EApp (EVar "number") (ELit (LString "largest")))) (fa "psHeld" (EApp (EVar "number") (ELit (LString "held")))) (fa "psCopied" (EApp (EVar "number") (ELit (LString "copied")))))))))) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ": `function` is one function's name, as `module.function`, and "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "name")))) (ELit (LString " is empty, holds a comma, a `*`, a tab or a line's end, or begins or ends with a space"))))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " has no `function` that is a string, the name of the function to make a region site")))))))))
(DTypeSig true "regionFunctionsOf" (TyFun (TyCon "Placement") (TyCon "String")))
(DFunDef false "regionFunctionsOf" ((PVar "p")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ELet false PWild (EAnnot (EVar "s") (TyCon "PlacedSite")) (EBinOp "++" (EVar "everyFunction") (EFieldAccess (EVar "s") "psFunction"))))) (EFieldAccess (EVar "p") "plSites"))))
(DData Public "RegionAsk" () ((variant "RegionsByDefault" (ConPos)) (variant "RegionsFrom" (ConPos (TyCon "String"))) (variant "RegionsNone" (ConPos))) ())
(DTypeSig true "regionFunctionsFor" (TyFun (TyCon "RegionAsk") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "regionFunctionsFor" ((PCon "RegionsNone") PWild) (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "")))))
(DFunDef false "regionFunctionsFor" ((PCon "RegionsFrom" (PVar "path")) PWild) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "Some") (EApp (EVar "regionFunctionsOf") (EVar "p"))))) (EApp (EApp (EVar "readPlacement") (EVar "path")) (EVar "text"))))))
(DFunDef false "regionFunctionsFor" ((PCon "RegionsByDefault") (PVar "input")) (EBlock (DoLet false false (PVar "path") (EApp (EVar "placementPathFor") (EVar "input"))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "envOr") (EVar "regionFunctionsEnv")) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "regionFunctionsFor") (EApp (EVar "RegionsFrom") (EVar "path"))) (EVar "input"))))))
(DTypeSig true "unknownSites" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unknownSites" ((PVar "asked") (PVar "mods")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "symbolNamed") (EVar "name")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EVar "everyFunction")) (EVar "name"))))) (EVar "asked")))) (DoLet false false (PVar "byModule") (EApp (EApp (EVar "omFromPairs") (EVar "mods")) (EVar "omEmpty"))) (DoLet false true (PVar "readings") (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "parts") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "name"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "at")) (EBlock (DoLet false false (PVar "mid") (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EVar "take") (EVar "at")) (EVar "parts")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "byModule")) (EApp (EVar "Some") (ETuple (EVar "mid") (EApp (EVar "written") (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EVar "drop") (EVar "at")) (EVar "parts")))))) (EVar "None")))))) (ERangeList (ELit (LInt 1)) (EBinOp "-" (EApp (EMethodRef "length") (EVar "parts")) (ELit (LInt 1))) true)))))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "seen") (PTuple (PVar "mid") PWild)) (EMatch (ETuple (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "seen")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "byModule"))) (arm (PTuple (PCon "False") (PCon "Some" (PVar "decls"))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "declBinderNames")) (EVar "decls"))) (EVar "omEmpty"))) (EVar "seen"))) (arm PWild () (EVar "seen"))))) (EVar "acc")) (EApp (EVar "readings") (EVar "name"))))) (EVar "omEmpty")) (EVar "names"))) (DoLet false true (PVar "known") (ELam ((PVar "name")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "mid") (PVar "named"))) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "omHasKey") (EVar "named"))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "functions"))))) (EApp (EVar "readings") (EVar "name"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "known") (EVar "name"))))) (EVar "names")))))
(DTypeSig true "unknownSiteHelp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unknownSiteHelp" ((PVar "name")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "endsWith") (ELit (LString "."))) (EVar "name"))) (ELit (LString "a function is named with its module, as `module.function`")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "name")) (ELit (LString "its module is named by its file's path: the placement is older than the program, or was written with the file elsewhere; `medaka regions` writes a new one")) (ELit (LString "the placement is older than the program; `medaka regions` writes a new one")))))
(DTypeSig true "symbolNamed" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "symbolNamed" ((PVar "name")) (EApp (EApp (EVar "contains") (ELit (LString "$"))) (EApp (EVar "written") (EVar "name"))))
(DTypeSig false "written" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "written" ((PVar "name")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "name")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EVar "name"))))
