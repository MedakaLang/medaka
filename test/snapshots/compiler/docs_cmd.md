# META
source_lines=356
stages=DESUGAR,MARK
# SOURCE
{- | `medaka docs [<topic>]`: the documentation this compiler was installed
   with, printed as Markdown, with no network.

   A topic is looked for as a name first: a page of the guide, then a library
   name, a module, a diagnostic code or a heading, then another language's name
   for one. One match is printed whole and several are listed, each with the
   topic that selects it. A topic that names nothing is searched for. -}

import char.{isDigit, isLowerAscii}
import args.{ArgSpec, Args(..), spec}
import driver.cli_args.{requireArgs}
import driver.install_root.{installedRoot}
import list.{partition, sortOn, take, unique}
import path.{basename, join, stem}
import string as Str
import support.path.{joinPath}
import support.stage_count.{stageExit}
import support.util.{typoWithin}
import tools.docs_catalog.{
  Catalog(..), DocEntry(..), DocKind(..), kindLabel, loadCheckout, loadInstalled
}
import tools.docs_search.{
  Hit(..), Matched(..), Page(..), Query(..), namesOf, newIndex, search, termsOf
}
import tools.docs_text.{entryText, importLine}

export
docsHelpText : String
docsHelpText =
  """
  medaka docs — Look something up in the documentation

  Usage:
    medaka docs              List the pages and the library modules
    medaka docs <topic>      Print what the documentation says about a topic

  A topic is one of:
    a library name           list.sortOn, sortOn, or another language's: nub
    a library module         json
    a page, by its name      one-page
    a diagnostic code        R-UNBOUND
    a few words to look for  remove duplicates

  The text is Markdown, read from the files installed with this compiler, so
  it describes this version and needs no network. When several things match,
  they are listed with the topic that selects each. When nothing does, the
  nearest names go to standard error and the exit code is 1.
  """

docsArgSpec : ArgSpec
docsArgSpec = spec "docs" []

export
runDocsCmd : List String -> <IO> Unit
runDocsCmd argv =
  let a = requireArgs docsArgSpec argv
  let topic = Str.unwords a.positionals
  match andThen (catalogAt (installedRoot ())) (answer topic)
    Ok text => putStrLn text
    Err why =>
      ePutStrLn "medaka docs: \{why}"
      stageExit 1

-- # The files

website : String
website = "https://medaka-lang.dev"

{- | The catalog of the compiler installed at `root`, or why there is none. A
   checkout has its documents in `docs/` and in the compiler's own directory. A
   release has them beside the agent service, and `agent-service/install.sh`
   moves them beside the toolchain. -}
catalogAt : String -> <IO> Result String Catalog
catalogAt root =
  let isRelease dir = fileExists (join dir "release.json")
  if fileExists (join root "compiler/medaka.toml") then
    mapErr damaged (loadCheckout root)
  else match find isRelease (releasePlaces root)
    Some dir => mapErr damaged (loadInstalled dir)
    None =>
      Err
        "this installation has no documentation: \{join root "agent-service/docs"} is missing. Read it at \{website}"

releasePlaces : String -> List String
releasePlaces root =
  [joinPath root "agent-service/docs", joinPath root "../docs"]

damaged : String -> String
damaged why =
  "the installed documentation cannot be read: \{why}. Read it at \{website}"

-- # What a topic selects

-- A document that is read from its first line to its last.
data DocPage = DocPage { short : String, title : String, file : String }

-- What a topic selects. Neither case is a failure, so this is no `Result`.
-- lint-disable-next-line rule-clone-type
data Found = Whole DocPage | Entry DocEntry

{- | What the documentation says about `topic`, or why it says nothing. -}
answer : String -> Catalog -> <IO> Result String String
answer topic catalog =
  let asked = Str.trim (Str.replaceAll "`" "" topic)
  let pages = pagesOf catalog
  if asked == "" then
    Ok (overview catalog pages)
  else match named catalog pages asked
    [] => searched catalog pages asked
    [Whole page] => readPage catalog page
    [Entry e] => Ok (shown catalog e)
    several => Ok (severalNamed catalog asked several)

-- A module goes before the functions that share its name, which are named after
-- it: `json` is the module, though `benchmark` has a function `json`.
severalNamed : Catalog -> String -> List Found -> String
severalNamed catalog asked found =
  let isModule f = match f
    Entry e => e.kind == StdlibModule && e.name == asked
    Whole _ => False
  match partition isModule found
    ([Entry m], others) =>
      let also = Str.join ", " (map (f => "`\{topicOf f}`") others)
      "\{shown catalog m}\n\nAlso called `\{asked}`: \{also}."
    _ => listed asked found

-- The chapters, in the order of the guide and then of the advanced topics.
pagesOf : Catalog -> List DocPage
pagesOf catalog = go "" catalog.entries
  where
    go _ [] = []
    go file (e :: rest)
      | e.kind == GuideSection && e.file /= file =
        DocPage { short = shortName e.file, title = e.name, file = e.file }
          :: go e.file rest
      | otherwise = go file rest

-- `effects-and-io` for `docs/guide/07-effects-and-io.md`: the number only orders
-- the chapters.
shortName : String -> String
shortName file = match Str.splitOnce "-" (stem file)
  Some (number, name) if number /= "" && Str.all isDigit number => name
  _ => stem file

-- What has the name [asked], from the surest reading of it to the loosest. An
-- id or a page's name selects one thing, whatever else is called that, so that
-- a listed topic always leads somewhere.
named : Catalog -> List DocPage -> String -> List Found
named catalog pages asked =
  let entries = catalog.entries
  let lower = Str.toLower asked
  let isPage p = elem asked [p.short, stem p.file, basename p.file]
  let calls matched e =
    any ((name, how) => name == asked && matched how) (namesOf e)
  let loosely e =
    any
      ((name, how) =>
        how == Exact
          && Str.toLower name == lower
          && (isLower asked || not (isLower name)))
      (namesOf e)
  firstFilled [
    () => map Whole (take 1 (filter isPage pages)),
    () => map Entry (take 1 (filter (e => e.id == asked) entries)),
    () => map Entry (filter (calls (== Exact)) entries),
    () => map Entry (filter (elem asked << constructorsOf) entries),
    () =>
      map Whole (filter (hasWords lower) pages)
        ++ map Entry (filter loosely entries),
    () => map Entry (filter (calls (/= Exact)) entries),
  ]

-- A name that starts with a small letter is a value's or a module's, so
-- `stdout` is not what someone who writes `Stdout` means.
isLower : String -> Bool
isLower name = Str.any isLowerAscii (Str.take 1 name)

-- The constructors a data type's declaration shows. They have no entries of
-- their own.
constructorsOf : DocEntry -> List String
constructorsOf e = match (e.kind, e.signature)
  (StdlibType, Some signature) => afterMarks (Str.words signature)
  _ => []

-- The word after each `=` or `|`.
afterMarks : List String -> List String
afterMarks (mark :: name :: rest)
  | mark == "=" || mark == "|" = name :: afterMarks rest
  | otherwise = afterMarks (name :: rest)
afterMarks _ = []

firstFilled : List (Unit -> List a) -> List a
firstFilled [] = []
firstFilled (next :: rest) = match next ()
  [] => firstFilled rest
  found => found

-- Whether the words of [asked] stand together in the name of a page, as
-- `effects` does in `effects-and-io`.
hasWords : String -> DocPage -> Bool
hasWords asked page =
  Str.contains "-\{Str.replaceAll " " "-" asked}-" "-\{page.short}-"

-- # Searching

-- The most matches that are listed.
mostListed : Int
mostListed = 10

-- An entry answers a query when it has more than half of its words. One with
-- fewer shares a common word with it, and is only offered as near.
searched : Catalog -> List DocPage -> String -> Result String String
searched catalog pages asked = match search (newIndex catalog) Query {
  text = asked,
  kinds = [],
  module_ = None,
  limit = 50,
  after = None,
}
  Err why => Err (display why)
  Ok page =>
    let wanted = length (unique (termsOf asked))
    let answers hit = wanted == 0 || hit.words * 2 > wanted
    match filter answers page.hits
      [] => Err (nothing catalog pages asked page.hits)
      [hit] => Ok (shown catalog hit.entry)
      hits => Ok (listed asked (map (hit => Entry hit.entry) hits))

nothing : Catalog -> List DocPage -> String -> List Hit -> String
nothing catalog pages asked hits =
  let near = match nearest catalog pages asked
    [] => map (hit => topicOf (Entry hit.entry)) (take 3 hits)
    close => close
  let advice =
    if isEmpty near then
      "`medaka docs` lists what there is"
    else
      "near it: \{Str.join ", " (map (t => "`medaka docs \{t}`") near)}"
  "nothing in the documentation matches `\{asked}`; \{advice}"

-- The topics a slip or two away from [asked], nearest first.
nearest : Catalog -> List DocPage -> String -> List String
nearest catalog pages asked =
  let limit = min 2 (max 1 (Str.length asked / 3))
  let lower = Str.toLower asked
  let slips name = typoWithin limit lower (Str.toLower name)
  let ofPage p = map (n => (n, topicOf (Whole p))) (slips p.short)
  let ofEntry e =
    map
      (n => (n, topicOf (Entry e)))
      (minimum (filterMap ((name, _) => slips name) (namesOf e)))
  let found = filterMap ofPage pages ++ filterMap ofEntry catalog.entries
  take 5 (unique (map snd (sortOn identity found)))

-- # What is printed

-- The topic that selects one thing and nothing else, as it is typed in a
-- shell.
topicOf : Found -> String
topicOf (Whole page) = page.short
topicOf (Entry e) =
  if Str.any (c => elem c (Str.chars " ()<>|&;*?$\"\\")) e.id then
    "'\{e.id}'"
  else
    e.id

listed : String -> List Found -> String
listed asked found =
  let shownFirst = take mostListed found
  let more = length found - length shownFirst
  let heading = match found
    first :: _ =>
      "`\{asked}` matches \{intToString (length found)} topics. Print one with `medaka docs <topic>`, such as `medaka docs \{topicOf first}`."
    [] => ""
  Str.join
    "\n"
    ([heading, ""]
      ++ map line shownFirst
      ++ (if more > 0 then
        ["", "\{intToString more} more are not listed."]
      else
        []))
  where
    line (Whole page) = "- `\{page.short}` (page): \{page.title}"
    line (Entry e) =
      let text = described e
      "- `\{topicOf (Entry e)}` (\{kindLabel e.kind})\{if text == "" then "" else ": \{text}"}"

-- The type and the first sentence of an entry, on one line.
described : DocEntry -> String
described e =
  [
      option "" (s => "`\{oneLine s}`") e.signature,
      Str.replaceAll "\n" " " e.summary,
    ]
    |> filter (/= "")
    |> Str.join ". "

-- A signature on one line. A type or an interface is shown by its head.
oneLine : String -> String
oneLine signature
  | any (word => Str.startsWith word signature) ["data ", "interface "] =
    Str.trim (fold before signature ["\n", "  --"])
  | otherwise = Str.unwords (Str.words signature)

-- The part of a text in front of a mark, all of it when it has none.
before : String -> String -> String
before text mark = option text fst (Str.splitOnce mark text)

shown : Catalog -> DocEntry -> String
shown catalog e =
  if e.kind == StdlibModule then
    moduleText catalog e
  else
    entryText "\{join catalog.root e.file}:\{intToString e.line}" e

-- A module's introduction and one line for each thing in it. The page itself
-- can be thirty thousand characters.
moduleText : Catalog -> DocEntry -> String
moduleText catalog m =
  let isIn e =
    e.module_ == Some m.name && not (elem e.kind [StdlibModule, StdlibInstance])
  let members = filter isIn catalog.entries
  let example = match members
    e :: _ =>
      "Print one of these with its examples: `medaka docs \{topicOf (Entry e)}`. "
    [] => ""
  Str.join "\n\n" [
    "# \{m.name}",
    optionOr "" (importLine m),
    m.body,
    "## In this module",
    Str.join "\n" (map (e => "- \{described e}") members),
    "\{example}The whole page is `\{join catalog.root m.file}`.",
  ]

readPage : Catalog -> DocPage -> <IO> Result String String
readPage catalog page =
  mapErr damaged (map Str.trimRight (readFile (join catalog.root page.file)))

overview : Catalog -> List DocPage -> String
overview catalog pages =
  let isAdvanced p = Str.contains "advanced/" p.file
  let (advanced, guide) = partition isAdvanced pages
  let modules = filter (e => e.kind == StdlibModule) catalog.entries
  let line p = "- `\{p.short}`: \{p.title}"
  Str.join "\n\n" [
    "# Medaka \{catalog.version}",
    "Print a topic with `medaka docs <topic>`. It is one of the pages or library modules below, a library name such as `list.sortOn`, a diagnostic code such as `R-UNBOUND`, or a few words to look for.",
    "## Guide",
    Str.join "\n" (map line guide),
    "## Advanced topics",
    Str.join "\n" (map line advanced),
    "## Library modules",
    Str.join ", " (map (e => "`\{e.name}`") modules),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isDigit" false) (mem "isLowerAscii" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "join" false) (mem "stem" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "typoWithin" false))))
(DUse false (UseGroup ("tools" "docs_catalog") ((mem "Catalog" true) (mem "DocEntry" true) (mem "DocKind" true) (mem "kindLabel" false) (mem "loadCheckout" false) (mem "loadInstalled" false))))
(DUse false (UseGroup ("tools" "docs_search") ((mem "Hit" true) (mem "Matched" true) (mem "Page" true) (mem "Query" true) (mem "namesOf" false) (mem "newIndex" false) (mem "search" false) (mem "termsOf" false))))
(DUse false (UseGroup ("tools" "docs_text") ((mem "entryText" false) (mem "importLine" false))))
(DTypeSig true "docsHelpText" (TyCon "String"))
(DFunDef false "docsHelpText" () (ELit (LString "medaka docs — Look something up in the documentation\n\nUsage:\n  medaka docs              List the pages and the library modules\n  medaka docs <topic>      Print what the documentation says about a topic\n\nA topic is one of:\n  a library name           list.sortOn, sortOn, or another language's: nub\n  a library module         json\n  a page, by its name      one-page\n  a diagnostic code        R-UNBOUND\n  a few words to look for  remove duplicates\n\nThe text is Markdown, read from the files installed with this compiler, so\nit describes this version and needs no network. When several things match,\nthey are listed with the topic that selects each. When nothing does, the\nnearest names go to standard error and the exit code is 1.\n")))
(DTypeSig false "docsArgSpec" (TyCon "ArgSpec"))
(DFunDef false "docsArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "docs"))) (EListLit)))
(DTypeSig true "runDocsCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocsCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "docsArgSpec")) (EVar "argv"))) (DoLet false false (PVar "topic") (EApp (EVar "Str.unwords") (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EMatch (EApp (EApp (EVar "andThen") (EApp (EVar "catalogAt") (EApp (EVar "installedRoot") (ELit LUnit)))) (EApp (EVar "answer") (EVar "topic"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStrLn") (EVar "text"))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka docs: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "website" (TyCon "String"))
(DFunDef false "website" () (ELit (LString "https://medaka-lang.dev")))
(DTypeSig false "catalogAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Catalog")))))
(DFunDef false "catalogAt" ((PVar "root")) (EBlock (DoLet false true (PVar "isRelease") (ELam ((PVar "dir")) (EApp (EVar "fileExists") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "release.json")))))) (DoExpr (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "compiler/medaka.toml")))) (EApp (EApp (EVar "mapErr") (EVar "damaged")) (EApp (EVar "loadCheckout") (EVar "root"))) (EMatch (EApp (EApp (EVar "find") (EVar "isRelease")) (EApp (EVar "releasePlaces") (EVar "root"))) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EVar "mapErr") (EVar "damaged")) (EApp (EVar "loadInstalled") (EVar "dir")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this installation has no documentation: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "agent-service/docs"))))) (ELit (LString " is missing. Read it at "))) (EApp (EVar "$core.display") (EVar "website"))) (ELit (LString ""))))))))))
(DTypeSig false "releasePlaces" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "releasePlaces" ((PVar "root")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "agent-service/docs"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "../docs")))))
(DTypeSig false "damaged" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "damaged" ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the installed documentation cannot be read: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Read it at "))) (EApp (EVar "$core.display") (EVar "website"))) (ELit (LString ""))))
(DData Private "DocPage" () ((variant "DocPage" (ConNamed (field "short" (TyCon "String")) (field "title" (TyCon "String")) (field "file" (TyCon "String"))))) ())
(DData Private "Found" () ((variant "Whole" (ConPos (TyCon "DocPage"))) (variant "Entry" (ConPos (TyCon "DocEntry")))) ())
(DTypeSig false "answer" (TyFun (TyCon "String") (TyFun (TyCon "Catalog") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "answer" ((PVar "topic") (PVar "catalog")) (EBlock (DoLet false false (PVar "asked") (EApp (EVar "Str.trim") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "topic")))) (DoLet false false (PVar "pages") (EApp (EVar "pagesOf") (EVar "catalog"))) (DoExpr (EIf (EBinOp "==" (EVar "asked") (ELit (LString ""))) (EApp (EVar "Ok") (EApp (EApp (EVar "overview") (EVar "catalog")) (EVar "pages"))) (EMatch (EApp (EApp (EApp (EVar "named") (EVar "catalog")) (EVar "pages")) (EVar "asked")) (arm (PList) () (EApp (EApp (EApp (EVar "searched") (EVar "catalog")) (EVar "pages")) (EVar "asked"))) (arm (PList (PCon "Whole" (PVar "page"))) () (EApp (EApp (EVar "readPage") (EVar "catalog")) (EVar "page"))) (arm (PList (PCon "Entry" (PVar "e"))) () (EApp (EVar "Ok") (EApp (EApp (EVar "shown") (EVar "catalog")) (EVar "e")))) (arm (PVar "several") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "severalNamed") (EVar "catalog")) (EVar "asked")) (EVar "several")))))))))
(DTypeSig false "severalNamed" (TyFun (TyCon "Catalog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Found")) (TyCon "String")))))
(DFunDef false "severalNamed" ((PVar "catalog") (PVar "asked") (PVar "found")) (EBlock (DoLet false true (PVar "isModule") (ELam ((PVar "f")) (EMatch (EVar "f") (arm (PCon "Entry" (PVar "e")) () (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "StdlibModule")) (EBinOp "==" (EFieldAccess (EVar "e") "name") (EVar "asked")))) (arm (PCon "Whole" PWild) () (EVar "False"))))) (DoExpr (EMatch (EApp (EApp (EVar "partition") (EVar "isModule")) (EVar "found")) (arm (PTuple (PList (PCon "Entry" (PVar "m"))) (PVar "others")) () (EBlock (DoLet false false (PVar "also") (EApp (EApp (EVar "Str.join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "topicOf") (EVar "f")))) (ELit (LString "`"))))) (EVar "others")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "shown") (EVar "catalog")) (EVar "m")))) (ELit (LString "\n\nAlso called `"))) (EApp (EVar "$core.display") (EVar "asked"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "also"))) (ELit (LString ".")))))) (arm PWild () (EApp (EApp (EVar "listed") (EVar "asked")) (EVar "found")))))))
(DTypeSig false "pagesOf" (TyFun (TyCon "Catalog") (TyApp (TyCon "List") (TyCon "DocPage"))))
(DFunDef false "pagesOf" ((PVar "catalog")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "file") (PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "GuideSection")) (EBinOp "/=" (EFieldAccess (EVar "e") "file") (EVar "file"))) (EBinOp "::" (ERecordCreate "DocPage" ((fa "short" (EApp (EVar "shortName") (EFieldAccess (EVar "e") "file"))) (fa "title" (EFieldAccess (EVar "e") "name")) (fa "file" (EFieldAccess (EVar "e") "file")))) (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "file")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "file")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EFieldAccess (EVar "catalog") "entries"))))
(DTypeSig false "shortName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shortName" ((PVar "file")) (EMatch (EApp (EApp (EVar "Str.splitOnce") (ELit (LString "-"))) (EApp (EVar "stem") (EVar "file"))) (arm (PCon "Some" (PTuple (PVar "number") (PVar "name"))) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "number") (ELit (LString ""))) (EApp (EApp (EVar "Str.all") (EVar "isDigit")) (EVar "number"))))) (EVar "name")) (arm PWild () (EApp (EVar "stem") (EVar "file")))))
(DTypeSig false "named" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Found"))))))
(DFunDef false "named" ((PVar "catalog") (PVar "pages") (PVar "asked")) (EBlock (DoLet false false (PVar "entries") (EFieldAccess (EVar "catalog") "entries")) (DoLet false false (PVar "lower") (EApp (EVar "Str.toLower") (EVar "asked"))) (DoLet false true (PVar "isPage") (ELam ((PVar "p")) (EApp (EApp (EVar "elem") (EVar "asked")) (EListLit (EFieldAccess (EVar "p") "short") (EApp (EVar "stem") (EFieldAccess (EVar "p") "file")) (EApp (EVar "basename") (EFieldAccess (EVar "p") "file")))))) (DoLet false true (PVar "calls") (ELam ((PVar "matched")) (ELam ((PVar "e")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "name") (PVar "how"))) (EBinOp "&&" (EBinOp "==" (EVar "name") (EVar "asked")) (EApp (EVar "matched") (EVar "how"))))) (EApp (EVar "namesOf") (EVar "e")))))) (DoLet false true (PVar "loosely") (ELam ((PVar "e")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "name") (PVar "how"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "how") (EVar "Exact")) (EBinOp "==" (EApp (EVar "Str.toLower") (EVar "name")) (EVar "lower"))) (EBinOp "||" (EApp (EVar "isLower") (EVar "asked")) (EApp (EVar "not") (EApp (EVar "isLower") (EVar "name"))))))) (EApp (EVar "namesOf") (EVar "e"))))) (DoExpr (EApp (EVar "firstFilled") (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EVar "map") (EVar "Whole")) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "filter") (EVar "isPage")) (EVar "pages"))))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "map") (EVar "Entry")) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "id") (EVar "asked")))) (EVar "entries"))))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "map") (EVar "Entry")) (EApp (EApp (EVar "filter") (EApp (EVar "calls") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Exact"))))) (EVar "entries")))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "map") (EVar "Entry")) (EApp (EApp (EVar "filter") (EBinOp "<<" (EApp (EVar "elem") (EVar "asked")) (EVar "constructorsOf"))) (EVar "entries")))) (ELam ((PLit LUnit)) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "Whole")) (EApp (EApp (EVar "filter") (EApp (EVar "hasWords") (EVar "lower"))) (EVar "pages"))) (EApp (EApp (EVar "map") (EVar "Entry")) (EApp (EApp (EVar "filter") (EVar "loosely")) (EVar "entries"))))) (ELam ((PLit LUnit)) (EApp (EApp (EVar "map") (EVar "Entry")) (EApp (EApp (EVar "filter") (EApp (EVar "calls") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "Exact"))))) (EVar "entries")))))))))
(DTypeSig false "isLower" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLower" ((PVar "name")) (EApp (EApp (EVar "Str.any") (EVar "isLowerAscii")) (EApp (EApp (EVar "Str.take") (ELit (LInt 1))) (EVar "name"))))
(DTypeSig false "constructorsOf" (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constructorsOf" ((PVar "e")) (EMatch (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "signature")) (arm (PTuple (PCon "StdlibType") (PCon "Some" (PVar "signature"))) () (EApp (EVar "afterMarks") (EApp (EVar "Str.words") (EVar "signature")))) (arm PWild () (EListLit))))
(DTypeSig false "afterMarks" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "afterMarks" ((PCons (PVar "mark") (PCons (PVar "name") (PVar "rest")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "mark") (ELit (LString "="))) (EBinOp "==" (EVar "mark") (ELit (LString "|")))) (EBinOp "::" (EVar "name") (EApp (EVar "afterMarks") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "afterMarks") (EBinOp "::" (EVar "name") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "afterMarks" (PWild) (EListLit))
(DTypeSig false "firstFilled" (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "firstFilled" ((PList)) (EListLit))
(DFunDef false "firstFilled" ((PCons (PVar "next") (PVar "rest"))) (EMatch (EApp (EVar "next") (ELit LUnit)) (arm (PList) () (EApp (EVar "firstFilled") (EVar "rest"))) (arm (PVar "found") () (EVar "found"))))
(DTypeSig false "hasWords" (TyFun (TyCon "String") (TyFun (TyCon "DocPage") (TyCon "Bool"))))
(DFunDef false "hasWords" ((PVar "asked") (PVar "page")) (EApp (EApp (EVar "Str.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString " "))) (ELit (LString "-"))) (EVar "asked")))) (ELit (LString "-")))) (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EFieldAccess (EVar "page") "short"))) (ELit (LString "-")))))
(DTypeSig false "mostListed" (TyCon "Int"))
(DFunDef false "mostListed" () (ELit (LInt 10)))
(DTypeSig false "searched" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "searched" ((PVar "catalog") (PVar "pages") (PVar "asked")) (EMatch (EApp (EApp (EVar "search") (EApp (EVar "newIndex") (EVar "catalog"))) (ERecordCreate "Query" ((fa "text" (EVar "asked")) (fa "kinds" (EListLit)) (fa "module_" (EVar "None")) (fa "limit" (ELit (LInt 50))) (fa "after" (EVar "None"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "display") (EVar "why")))) (arm (PCon "Ok" (PVar "page")) () (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "length") (EApp (EVar "unique") (EApp (EVar "termsOf") (EVar "asked"))))) (DoLet false true (PVar "answers") (ELam ((PVar "hit")) (EBinOp "||" (EBinOp "==" (EVar "wanted") (ELit (LInt 0))) (EBinOp ">" (EBinOp "*" (EFieldAccess (EVar "hit") "words") (ELit (LInt 2))) (EVar "wanted"))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EVar "answers")) (EFieldAccess (EVar "page") "hits")) (arm (PList) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "nothing") (EVar "catalog")) (EVar "pages")) (EVar "asked")) (EFieldAccess (EVar "page") "hits")))) (arm (PList (PVar "hit")) () (EApp (EVar "Ok") (EApp (EApp (EVar "shown") (EVar "catalog")) (EFieldAccess (EVar "hit") "entry")))) (arm (PVar "hits") () (EApp (EVar "Ok") (EApp (EApp (EVar "listed") (EVar "asked")) (EApp (EApp (EVar "map") (ELam ((PVar "hit")) (EApp (EVar "Entry") (EFieldAccess (EVar "hit") "entry")))) (EVar "hits")))))))))))
(DTypeSig false "nothing" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Hit")) (TyCon "String"))))))
(DFunDef false "nothing" ((PVar "catalog") (PVar "pages") (PVar "asked") (PVar "hits")) (EBlock (DoLet false false (PVar "near") (EMatch (EApp (EApp (EApp (EVar "nearest") (EVar "catalog")) (EVar "pages")) (EVar "asked")) (arm (PList) () (EApp (EApp (EVar "map") (ELam ((PVar "hit")) (EApp (EVar "topicOf") (EApp (EVar "Entry") (EFieldAccess (EVar "hit") "entry"))))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EVar "hits")))) (arm (PVar "close") () (EVar "close")))) (DoLet false false (PVar "advice") (EIf (EApp (EVar "isEmpty") (EVar "near")) (ELit (LString "`medaka docs` lists what there is")) (EBinOp "++" (EBinOp "++" (ELit (LString "near it: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EBinOp "++" (EBinOp "++" (ELit (LString "`medaka docs ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`"))))) (EVar "near"))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "nothing in the documentation matches `")) (EApp (EVar "$core.display") (EVar "asked"))) (ELit (LString "`; "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))
(DTypeSig false "nearest" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nearest" ((PVar "catalog") (PVar "pages") (PVar "asked")) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EVar "min") (ELit (LInt 2))) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EBinOp "/" (EApp (EVar "Str.length") (EVar "asked")) (ELit (LInt 3)))))) (DoLet false false (PVar "lower") (EApp (EVar "Str.toLower") (EVar "asked"))) (DoLet false true (PVar "slips") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "typoWithin") (EVar "limit")) (EVar "lower")) (EApp (EVar "Str.toLower") (EVar "name"))))) (DoLet false true (PVar "ofPage") (ELam ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "topicOf") (EApp (EVar "Whole") (EVar "p")))))) (EApp (EVar "slips") (EFieldAccess (EVar "p") "short"))))) (DoLet false true (PVar "ofEntry") (ELam ((PVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "topicOf") (EApp (EVar "Entry") (EVar "e")))))) (EApp (EVar "minimum") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "slips") (EVar "name")))) (EApp (EVar "namesOf") (EVar "e"))))))) (DoLet false false (PVar "found") (EBinOp "++" (EApp (EApp (EVar "filterMap") (EVar "ofPage")) (EVar "pages")) (EApp (EApp (EVar "filterMap") (EVar "ofEntry")) (EFieldAccess (EVar "catalog") "entries")))) (DoExpr (EApp (EApp (EVar "take") (ELit (LInt 5))) (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "sortOn") (EVar "identity")) (EVar "found"))))))))
(DTypeSig false "topicOf" (TyFun (TyCon "Found") (TyCon "String")))
(DFunDef false "topicOf" ((PCon "Whole" (PVar "page"))) (EFieldAccess (EVar "page") "short"))
(DFunDef false "topicOf" ((PCon "Entry" (PVar "e"))) (EIf (EApp (EApp (EVar "Str.any") (ELam ((PVar "c")) (EApp (EApp (EVar "elem") (EVar "c")) (EApp (EVar "Str.chars") (ELit (LString " ()<>|&;*?$\"\\")))))) (EFieldAccess (EVar "e") "id")) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "id"))) (ELit (LString "'"))) (EFieldAccess (EVar "e") "id")))
(DTypeSig false "listed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Found")) (TyCon "String"))))
(DFunDef false "listed" ((PVar "asked") (PVar "found")) (ELetGroup ((lgb "line" (clause ((PCon "Whole" (PVar "page"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "page") "short"))) (ELit (LString "` (page): "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "page") "title"))) (ELit (LString "")))) (clause ((PCon "Entry" (PVar "e"))) (EBlock (DoLet false false (PVar "text") (EApp (EVar "described") (EVar "e"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- `")) (EApp (EVar "$core.display") (EApp (EVar "topicOf") (EApp (EVar "Entry") (EVar "e"))))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "kindLabel") (EFieldAccess (EVar "e") "kind")))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (ELit (LString "")))))))) (EBlock (DoLet false false (PVar "shownFirst") (EApp (EApp (EVar "take") (EVar "mostListed")) (EVar "found"))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "found")) (EApp (EVar "length") (EVar "shownFirst")))) (DoLet false false (PVar "heading") (EMatch (EVar "found") (arm (PCons (PVar "first") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "asked"))) (ELit (LString "` matches "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "found"))))) (ELit (LString " topics. Print one with `medaka docs <topic>`, such as `medaka docs "))) (EApp (EVar "$core.display") (EApp (EVar "topicOf") (EVar "first")))) (ELit (LString "`.")))) (arm (PList) () (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "heading") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "line")) (EVar "shownFirst"))) (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EListLit (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more are not listed.")))) (EListLit))))))))
(DTypeSig false "described" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "described" ((PVar "e")) (EBinOp "|>" (EBinOp "|>" (EListLit (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "oneLine") (EVar "s")))) (ELit (LString "`"))))) (EFieldAccess (EVar "e") "signature")) (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "\n"))) (ELit (LString " "))) (EFieldAccess (EVar "e") "summary"))) (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "")))))) (EApp (EVar "Str.join") (ELit (LString ". ")))))
(DTypeSig false "oneLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneLine" ((PVar "signature")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "word")) (EApp (EApp (EVar "Str.startsWith") (EVar "word")) (EVar "signature")))) (EListLit (ELit (LString "data ")) (ELit (LString "interface ")))) (EApp (EVar "Str.trim") (EApp (EApp (EApp (EVar "fold") (EVar "before")) (EVar "signature")) (EListLit (ELit (LString "\n")) (ELit (LString "  --"))))) (EIf (EVar "otherwise") (EApp (EVar "Str.unwords") (EApp (EVar "Str.words") (EVar "signature"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "before" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "before" ((PVar "text") (PVar "mark")) (EApp (EApp (EApp (EVar "option") (EVar "text")) (EVar "fst")) (EApp (EApp (EVar "Str.splitOnce") (EVar "mark")) (EVar "text"))))
(DTypeSig false "shown" (TyFun (TyCon "Catalog") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "shown" ((PVar "catalog") (PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "StdlibModule")) (EApp (EApp (EVar "moduleText") (EVar "catalog")) (EVar "e")) (EApp (EApp (EVar "entryText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EFieldAccess (EVar "catalog") "root")) (EFieldAccess (EVar "e") "file")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "e") "line")))) (ELit (LString "")))) (EVar "e"))))
(DTypeSig false "moduleText" (TyFun (TyCon "Catalog") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "moduleText" ((PVar "catalog") (PVar "m")) (EBlock (DoLet false true (PVar "isIn") (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "module_") (EApp (EVar "Some") (EFieldAccess (EVar "m") "name"))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EFieldAccess (EVar "e") "kind")) (EListLit (EVar "StdlibModule") (EVar "StdlibInstance"))))))) (DoLet false false (PVar "members") (EApp (EApp (EVar "filter") (EVar "isIn")) (EFieldAccess (EVar "catalog") "entries"))) (DoLet false false (PVar "example") (EMatch (EVar "members") (arm (PCons (PVar "e") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "Print one of these with its examples: `medaka docs ")) (EApp (EVar "$core.display") (EApp (EVar "topicOf") (EApp (EVar "Entry") (EVar "e"))))) (ELit (LString "`. ")))) (arm (PList) () (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "Str.join") (ELit (LString "\n\n"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "# ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString ""))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "importLine") (EVar "m"))) (EFieldAccess (EVar "m") "body") (ELit (LString "## In this module")) (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "- ")) (EApp (EVar "$core.display") (EApp (EVar "described") (EVar "e")))) (ELit (LString ""))))) (EVar "members"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString "The whole page is `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EFieldAccess (EVar "catalog") "root")) (EFieldAccess (EVar "m") "file")))) (ELit (LString "`."))))))))
(DTypeSig false "readPage" (TyFun (TyCon "Catalog") (TyFun (TyCon "DocPage") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readPage" ((PVar "catalog") (PVar "page")) (EApp (EApp (EVar "mapErr") (EVar "damaged")) (EApp (EApp (EVar "map") (EVar "Str.trimRight")) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EFieldAccess (EVar "catalog") "root")) (EFieldAccess (EVar "page") "file"))))))
(DTypeSig false "overview" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyCon "String"))))
(DFunDef false "overview" ((PVar "catalog") (PVar "pages")) (EBlock (DoLet false true (PVar "isAdvanced") (ELam ((PVar "p")) (EApp (EApp (EVar "Str.contains") (ELit (LString "advanced/"))) (EFieldAccess (EVar "p") "file")))) (DoLet false false (PTuple (PVar "advanced") (PVar "guide")) (EApp (EApp (EVar "partition") (EVar "isAdvanced")) (EVar "pages"))) (DoLet false false (PVar "modules") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "StdlibModule")))) (EFieldAccess (EVar "catalog") "entries"))) (DoLet false true (PVar "line") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "short"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "title"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "Str.join") (ELit (LString "\n\n"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "# Medaka ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "catalog") "version"))) (ELit (LString ""))) (ELit (LString "Print a topic with `medaka docs <topic>`. It is one of the pages or library modules below, a library name such as `list.sortOn`, a diagnostic code such as `R-UNBOUND`, or a few words to look for.")) (ELit (LString "## Guide")) (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "line")) (EVar "guide"))) (ELit (LString "## Advanced topics")) (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "line")) (EVar "advanced"))) (ELit (LString "## Library modules")) (EApp (EApp (EVar "Str.join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "name"))) (ELit (LString "`"))))) (EVar "modules"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isDigit" false) (mem "isLowerAscii" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "Args" true) (mem "spec" false))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "join" false) (mem "stem" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "typoWithin" false))))
(DUse false (UseGroup ("tools" "docs_catalog") ((mem "Catalog" true) (mem "DocEntry" true) (mem "DocKind" true) (mem "kindLabel" false) (mem "loadCheckout" false) (mem "loadInstalled" false))))
(DUse false (UseGroup ("tools" "docs_search") ((mem "Hit" true) (mem "Matched" true) (mem "Page" true) (mem "Query" true) (mem "namesOf" false) (mem "newIndex" false) (mem "search" false) (mem "termsOf" false))))
(DUse false (UseGroup ("tools" "docs_text") ((mem "entryText" false) (mem "importLine" false))))
(DTypeSig true "docsHelpText" (TyCon "String"))
(DFunDef false "docsHelpText" () (ELit (LString "medaka docs — Look something up in the documentation\n\nUsage:\n  medaka docs              List the pages and the library modules\n  medaka docs <topic>      Print what the documentation says about a topic\n\nA topic is one of:\n  a library name           list.sortOn, sortOn, or another language's: nub\n  a library module         json\n  a page, by its name      one-page\n  a diagnostic code        R-UNBOUND\n  a few words to look for  remove duplicates\n\nThe text is Markdown, read from the files installed with this compiler, so\nit describes this version and needs no network. When several things match,\nthey are listed with the topic that selects each. When nothing does, the\nnearest names go to standard error and the exit code is 1.\n")))
(DTypeSig false "docsArgSpec" (TyCon "ArgSpec"))
(DFunDef false "docsArgSpec" () (EApp (EApp (EVar "spec") (ELit (LString "docs"))) (EListLit)))
(DTypeSig true "runDocsCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runDocsCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "docsArgSpec")) (EVar "argv"))) (DoLet false false (PVar "topic") (EApp (EVar "Str.unwords") (EFieldAccess (EVar "a") "positionals"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EVar "catalogAt") (EApp (EVar "installedRoot") (ELit LUnit)))) (EApp (EVar "answer") (EVar "topic"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStrLn") (EVar "text"))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka docs: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))))))
(DTypeSig false "website" (TyCon "String"))
(DFunDef false "website" () (ELit (LString "https://medaka-lang.dev")))
(DTypeSig false "catalogAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Catalog")))))
(DFunDef false "catalogAt" ((PVar "root")) (EBlock (DoLet false true (PVar "isRelease") (ELam ((PVar "dir")) (EApp (EVar "fileExists") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "release.json")))))) (DoExpr (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "compiler/medaka.toml")))) (EApp (EApp (EVar "mapErr") (EVar "damaged")) (EApp (EVar "loadCheckout") (EVar "root"))) (EMatch (EApp (EApp (EDictApp "find") (EVar "isRelease")) (EApp (EVar "releasePlaces") (EVar "root"))) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EVar "mapErr") (EVar "damaged")) (EApp (EVar "loadInstalled") (EVar "dir")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this installation has no documentation: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "agent-service/docs"))))) (ELit (LString " is missing. Read it at "))) (EApp (EVar "$core.display") (EVar "website"))) (ELit (LString ""))))))))))
(DTypeSig false "releasePlaces" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "releasePlaces" ((PVar "root")) (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "agent-service/docs"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "../docs")))))
(DTypeSig false "damaged" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "damaged" ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the installed documentation cannot be read: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Read it at "))) (EApp (EVar "$core.display") (EVar "website"))) (ELit (LString ""))))
(DData Private "DocPage" () ((variant "DocPage" (ConNamed (field "short" (TyCon "String")) (field "title" (TyCon "String")) (field "file" (TyCon "String"))))) ())
(DData Private "Found" () ((variant "Whole" (ConPos (TyCon "DocPage"))) (variant "Entry" (ConPos (TyCon "DocEntry")))) ())
(DTypeSig false "answer" (TyFun (TyCon "String") (TyFun (TyCon "Catalog") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "answer" ((PVar "topic") (PVar "catalog")) (EBlock (DoLet false false (PVar "asked") (EApp (EVar "Str.trim") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "topic")))) (DoLet false false (PVar "pages") (EApp (EVar "pagesOf") (EVar "catalog"))) (DoExpr (EIf (EBinOp "==" (EVar "asked") (ELit (LString ""))) (EApp (EVar "Ok") (EApp (EApp (EVar "overview") (EVar "catalog")) (EVar "pages"))) (EMatch (EApp (EApp (EApp (EVar "named") (EVar "catalog")) (EVar "pages")) (EVar "asked")) (arm (PList) () (EApp (EApp (EApp (EVar "searched") (EVar "catalog")) (EVar "pages")) (EVar "asked"))) (arm (PList (PCon "Whole" (PVar "page"))) () (EApp (EApp (EVar "readPage") (EVar "catalog")) (EVar "page"))) (arm (PList (PCon "Entry" (PVar "e"))) () (EApp (EVar "Ok") (EApp (EApp (EVar "shown") (EVar "catalog")) (EVar "e")))) (arm (PVar "several") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "severalNamed") (EVar "catalog")) (EVar "asked")) (EVar "several")))))))))
(DTypeSig false "severalNamed" (TyFun (TyCon "Catalog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Found")) (TyCon "String")))))
(DFunDef false "severalNamed" ((PVar "catalog") (PVar "asked") (PVar "found")) (EBlock (DoLet false true (PVar "isModule") (ELam ((PVar "f")) (EMatch (EVar "f") (arm (PCon "Entry" (PVar "e")) () (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "StdlibModule")) (EBinOp "==" (EFieldAccess (EVar "e") "name") (EVar "asked")))) (arm (PCon "Whole" PWild) () (EVar "False"))))) (DoExpr (EMatch (EApp (EApp (EVar "partition") (EVar "isModule")) (EVar "found")) (arm (PTuple (PList (PCon "Entry" (PVar "m"))) (PVar "others")) () (EBlock (DoLet false false (PVar "also") (EApp (EApp (EVar "Str.join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "topicOf") (EVar "f")))) (ELit (LString "`"))))) (EVar "others")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "shown") (EVar "catalog")) (EVar "m")))) (ELit (LString "\n\nAlso called `"))) (EApp (EVar "$core.display") (EVar "asked"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "also"))) (ELit (LString ".")))))) (arm PWild () (EApp (EApp (EVar "listed") (EVar "asked")) (EVar "found")))))))
(DTypeSig false "pagesOf" (TyFun (TyCon "Catalog") (TyApp (TyCon "List") (TyCon "DocPage"))))
(DFunDef false "pagesOf" ((PVar "catalog")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "file") (PCons (PVar "e") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "GuideSection")) (EBinOp "/=" (EFieldAccess (EVar "e") "file") (EVar "file"))) (EBinOp "::" (ERecordCreate "DocPage" ((fa "short" (EApp (EVar "shortName") (EFieldAccess (EVar "e") "file"))) (fa "title" (EFieldAccess (EVar "e") "name")) (fa "file" (EFieldAccess (EVar "e") "file")))) (EApp (EApp (EVar "go") (EFieldAccess (EVar "e") "file")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EVar "file")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EFieldAccess (EVar "catalog") "entries"))))
(DTypeSig false "shortName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shortName" ((PVar "file")) (EMatch (EApp (EApp (EVar "Str.splitOnce") (ELit (LString "-"))) (EApp (EVar "stem") (EVar "file"))) (arm (PCon "Some" (PTuple (PVar "number") (PVar "name"))) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "number") (ELit (LString ""))) (EApp (EApp (EVar "Str.all") (EVar "isDigit")) (EVar "number"))))) (EVar "name")) (arm PWild () (EApp (EVar "stem") (EVar "file")))))
(DTypeSig false "named" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Found"))))))
(DFunDef false "named" ((PVar "catalog") (PVar "pages") (PVar "asked")) (EBlock (DoLet false false (PVar "entries") (EFieldAccess (EVar "catalog") "entries")) (DoLet false false (PVar "lower") (EApp (EVar "Str.toLower") (EVar "asked"))) (DoLet false true (PVar "isPage") (ELam ((PVar "p")) (EApp (EApp (EDictApp "elem") (EVar "asked")) (EListLit (EFieldAccess (EVar "p") "short") (EApp (EVar "stem") (EFieldAccess (EVar "p") "file")) (EApp (EVar "basename") (EFieldAccess (EVar "p") "file")))))) (DoLet false true (PVar "calls") (ELam ((PVar "matched")) (ELam ((PVar "e")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "name") (PVar "how"))) (EBinOp "&&" (EBinOp "==" (EVar "name") (EVar "asked")) (EApp (EVar "matched") (EVar "how"))))) (EApp (EVar "namesOf") (EVar "e")))))) (DoLet false true (PVar "loosely") (ELam ((PVar "e")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "name") (PVar "how"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "how") (EVar "Exact")) (EBinOp "==" (EApp (EVar "Str.toLower") (EVar "name")) (EVar "lower"))) (EBinOp "||" (EApp (EVar "isLower") (EVar "asked")) (EApp (EVar "not") (EApp (EVar "isLower") (EVar "name"))))))) (EApp (EVar "namesOf") (EVar "e"))))) (DoExpr (EApp (EVar "firstFilled") (EListLit (ELam ((PLit LUnit)) (EApp (EApp (EMethodRef "map") (EVar "Whole")) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EMethodRef "filter") (EVar "isPage")) (EVar "pages"))))) (ELam ((PLit LUnit)) (EApp (EApp (EMethodRef "map") (EVar "Entry")) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "id") (EVar "asked")))) (EVar "entries"))))) (ELam ((PLit LUnit)) (EApp (EApp (EMethodRef "map") (EVar "Entry")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "calls") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Exact"))))) (EVar "entries")))) (ELam ((PLit LUnit)) (EApp (EApp (EMethodRef "map") (EVar "Entry")) (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EApp (EDictApp "elem") (EVar "asked")) (EVar "constructorsOf"))) (EVar "entries")))) (ELam ((PLit LUnit)) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "Whole")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "hasWords") (EVar "lower"))) (EVar "pages"))) (EApp (EApp (EMethodRef "map") (EVar "Entry")) (EApp (EApp (EMethodRef "filter") (EVar "loosely")) (EVar "entries"))))) (ELam ((PLit LUnit)) (EApp (EApp (EMethodRef "map") (EVar "Entry")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "calls") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "Exact"))))) (EVar "entries")))))))))
(DTypeSig false "isLower" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLower" ((PVar "name")) (EApp (EApp (EVar "Str.any") (EVar "isLowerAscii")) (EApp (EApp (EVar "Str.take") (ELit (LInt 1))) (EVar "name"))))
(DTypeSig false "constructorsOf" (TyFun (TyCon "DocEntry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constructorsOf" ((PVar "e")) (EMatch (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "signature")) (arm (PTuple (PCon "StdlibType") (PCon "Some" (PVar "signature"))) () (EApp (EVar "afterMarks") (EApp (EVar "Str.words") (EVar "signature")))) (arm PWild () (EListLit))))
(DTypeSig false "afterMarks" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "afterMarks" ((PCons (PVar "mark") (PCons (PVar "name") (PVar "rest")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "mark") (ELit (LString "="))) (EBinOp "==" (EVar "mark") (ELit (LString "|")))) (EBinOp "::" (EVar "name") (EApp (EVar "afterMarks") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "afterMarks") (EBinOp "::" (EVar "name") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "afterMarks" (PWild) (EListLit))
(DTypeSig false "firstFilled" (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "firstFilled" ((PList)) (EListLit))
(DFunDef false "firstFilled" ((PCons (PVar "next") (PVar "rest"))) (EMatch (EApp (EVar "next") (ELit LUnit)) (arm (PList) () (EApp (EVar "firstFilled") (EVar "rest"))) (arm (PVar "found") () (EVar "found"))))
(DTypeSig false "hasWords" (TyFun (TyCon "String") (TyFun (TyCon "DocPage") (TyCon "Bool"))))
(DFunDef false "hasWords" ((PVar "asked") (PVar "page")) (EApp (EApp (EVar "Str.contains") (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString " "))) (ELit (LString "-"))) (EVar "asked")))) (ELit (LString "-")))) (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EFieldAccess (EVar "page") "short"))) (ELit (LString "-")))))
(DTypeSig false "mostListed" (TyCon "Int"))
(DFunDef false "mostListed" () (ELit (LInt 10)))
(DTypeSig false "searched" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "searched" ((PVar "catalog") (PVar "pages") (PVar "asked")) (EMatch (EApp (EApp (EVar "search") (EApp (EVar "newIndex") (EVar "catalog"))) (ERecordCreate "Query" ((fa "text" (EVar "asked")) (fa "kinds" (EListLit)) (fa "module_" (EVar "None")) (fa "limit" (ELit (LInt 50))) (fa "after" (EVar "None"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EMethodRef "display") (EVar "why")))) (arm (PCon "Ok" (PVar "page")) () (EBlock (DoLet false false (PVar "wanted") (EApp (EMethodRef "length") (EApp (EVar "unique") (EApp (EVar "termsOf") (EVar "asked"))))) (DoLet false true (PVar "answers") (ELam ((PVar "hit")) (EBinOp "||" (EBinOp "==" (EVar "wanted") (ELit (LInt 0))) (EBinOp ">" (EBinOp "*" (EFieldAccess (EVar "hit") "words") (ELit (LInt 2))) (EVar "wanted"))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EVar "answers")) (EFieldAccess (EVar "page") "hits")) (arm (PList) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "nothing") (EVar "catalog")) (EVar "pages")) (EVar "asked")) (EFieldAccess (EVar "page") "hits")))) (arm (PList (PVar "hit")) () (EApp (EVar "Ok") (EApp (EApp (EVar "shown") (EVar "catalog")) (EFieldAccess (EVar "hit") "entry")))) (arm (PVar "hits") () (EApp (EVar "Ok") (EApp (EApp (EVar "listed") (EVar "asked")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "hit")) (EApp (EVar "Entry") (EFieldAccess (EVar "hit") "entry")))) (EVar "hits")))))))))))
(DTypeSig false "nothing" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Hit")) (TyCon "String"))))))
(DFunDef false "nothing" ((PVar "catalog") (PVar "pages") (PVar "asked") (PVar "hits")) (EBlock (DoLet false false (PVar "near") (EMatch (EApp (EApp (EApp (EVar "nearest") (EVar "catalog")) (EVar "pages")) (EVar "asked")) (arm (PList) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "hit")) (EApp (EVar "topicOf") (EApp (EVar "Entry") (EFieldAccess (EVar "hit") "entry"))))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EVar "hits")))) (arm (PVar "close") () (EVar "close")))) (DoLet false false (PVar "advice") (EIf (EApp (EMethodRef "isEmpty") (EVar "near")) (ELit (LString "`medaka docs` lists what there is")) (EBinOp "++" (EBinOp "++" (ELit (LString "near it: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EBinOp "++" (EBinOp "++" (ELit (LString "`medaka docs ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`"))))) (EVar "near"))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "nothing in the documentation matches `")) (EApp (EVar "$core.display") (EVar "asked"))) (ELit (LString "`; "))) (EApp (EVar "$core.display") (EVar "advice"))) (ELit (LString ""))))))
(DTypeSig false "nearest" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nearest" ((PVar "catalog") (PVar "pages") (PVar "asked")) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EMethodRef "min") (ELit (LInt 2))) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EBinOp "/" (EApp (EVar "Str.length") (EVar "asked")) (ELit (LInt 3)))))) (DoLet false false (PVar "lower") (EApp (EVar "Str.toLower") (EVar "asked"))) (DoLet false true (PVar "slips") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "typoWithin") (EVar "limit")) (EVar "lower")) (EApp (EVar "Str.toLower") (EVar "name"))))) (DoLet false true (PVar "ofPage") (ELam ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "topicOf") (EApp (EVar "Whole") (EVar "p")))))) (EApp (EVar "slips") (EFieldAccess (EVar "p") "short"))))) (DoLet false true (PVar "ofEntry") (ELam ((PVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "topicOf") (EApp (EVar "Entry") (EVar "e")))))) (EApp (EDictApp "minimum") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "slips") (EVar "name")))) (EApp (EVar "namesOf") (EVar "e"))))))) (DoLet false false (PVar "found") (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (EVar "ofPage")) (EVar "pages")) (EApp (EApp (EMethodRef "filterMap") (EVar "ofEntry")) (EFieldAccess (EVar "catalog") "entries")))) (DoExpr (EApp (EApp (EVar "take") (ELit (LInt 5))) (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "sortOn") (EVar "identity")) (EVar "found"))))))))
(DTypeSig false "topicOf" (TyFun (TyCon "Found") (TyCon "String")))
(DFunDef false "topicOf" ((PCon "Whole" (PVar "page"))) (EFieldAccess (EVar "page") "short"))
(DFunDef false "topicOf" ((PCon "Entry" (PVar "e"))) (EIf (EApp (EApp (EVar "Str.any") (ELam ((PVar "c")) (EApp (EApp (EDictApp "elem") (EVar "c")) (EApp (EVar "Str.chars") (ELit (LString " ()<>|&;*?$\"\\")))))) (EFieldAccess (EVar "e") "id")) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "id"))) (ELit (LString "'"))) (EFieldAccess (EVar "e") "id")))
(DTypeSig false "listed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Found")) (TyCon "String"))))
(DFunDef false "listed" ((PVar "asked") (PVar "found")) (ELetGroup ((lgb "line" (clause ((PCon "Whole" (PVar "page"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "page") "short"))) (ELit (LString "` (page): "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "page") "title"))) (ELit (LString "")))) (clause ((PCon "Entry" (PVar "e"))) (EBlock (DoLet false false (PVar "text") (EApp (EVar "described") (EVar "e"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- `")) (EApp (EVar "$core.display") (EApp (EVar "topicOf") (EApp (EVar "Entry") (EVar "e"))))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "kindLabel") (EFieldAccess (EVar "e") "kind")))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (ELit (LString "")))))))) (EBlock (DoLet false false (PVar "shownFirst") (EApp (EApp (EVar "take") (EVar "mostListed")) (EVar "found"))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "found")) (EApp (EMethodRef "length") (EVar "shownFirst")))) (DoLet false false (PVar "heading") (EMatch (EVar "found") (arm (PCons (PVar "first") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "asked"))) (ELit (LString "` matches "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "found"))))) (ELit (LString " topics. Print one with `medaka docs <topic>`, such as `medaka docs "))) (EApp (EVar "$core.display") (EApp (EVar "topicOf") (EVar "first")))) (ELit (LString "`.")))) (arm (PList) () (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EListLit (EVar "heading") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "line")) (EVar "shownFirst"))) (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EListLit (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more are not listed.")))) (EListLit))))))))
(DTypeSig false "described" (TyFun (TyCon "DocEntry") (TyCon "String")))
(DFunDef false "described" ((PVar "e")) (EBinOp "|>" (EBinOp "|>" (EListLit (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "oneLine") (EVar "s")))) (ELit (LString "`"))))) (EFieldAccess (EVar "e") "signature")) (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "\n"))) (ELit (LString " "))) (EFieldAccess (EVar "e") "summary"))) (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "")))))) (EApp (EVar "Str.join") (ELit (LString ". ")))))
(DTypeSig false "oneLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneLine" ((PVar "signature")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "word")) (EApp (EApp (EVar "Str.startsWith") (EVar "word")) (EVar "signature")))) (EListLit (ELit (LString "data ")) (ELit (LString "interface ")))) (EApp (EVar "Str.trim") (EApp (EApp (EApp (EMethodRef "fold") (EVar "before")) (EVar "signature")) (EListLit (ELit (LString "\n")) (ELit (LString "  --"))))) (EIf (EVar "otherwise") (EApp (EVar "Str.unwords") (EApp (EVar "Str.words") (EVar "signature"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "before" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "before" ((PVar "text") (PVar "mark")) (EApp (EApp (EApp (EVar "option") (EVar "text")) (EVar "fst")) (EApp (EApp (EVar "Str.splitOnce") (EVar "mark")) (EVar "text"))))
(DTypeSig false "shown" (TyFun (TyCon "Catalog") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "shown" ((PVar "catalog") (PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "StdlibModule")) (EApp (EApp (EVar "moduleText") (EVar "catalog")) (EVar "e")) (EApp (EApp (EVar "entryText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EFieldAccess (EVar "catalog") "root")) (EFieldAccess (EVar "e") "file")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "e") "line")))) (ELit (LString "")))) (EVar "e"))))
(DTypeSig false "moduleText" (TyFun (TyCon "Catalog") (TyFun (TyCon "DocEntry") (TyCon "String"))))
(DFunDef false "moduleText" ((PVar "catalog") (PVar "m")) (EBlock (DoLet false true (PVar "isIn") (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "module_") (EApp (EVar "Some") (EFieldAccess (EVar "m") "name"))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "e") "kind")) (EListLit (EVar "StdlibModule") (EVar "StdlibInstance"))))))) (DoLet false false (PVar "members") (EApp (EApp (EMethodRef "filter") (EVar "isIn")) (EFieldAccess (EVar "catalog") "entries"))) (DoLet false false (PVar "example") (EMatch (EVar "members") (arm (PCons (PVar "e") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "Print one of these with its examples: `medaka docs ")) (EApp (EVar "$core.display") (EApp (EVar "topicOf") (EApp (EVar "Entry") (EVar "e"))))) (ELit (LString "`. ")))) (arm (PList) () (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "Str.join") (ELit (LString "\n\n"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "# ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "name"))) (ELit (LString ""))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "importLine") (EVar "m"))) (EFieldAccess (EVar "m") "body") (ELit (LString "## In this module")) (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "- ")) (EApp (EVar "$core.display") (EApp (EVar "described") (EVar "e")))) (ELit (LString ""))))) (EVar "members"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString "The whole page is `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EFieldAccess (EVar "catalog") "root")) (EFieldAccess (EVar "m") "file")))) (ELit (LString "`."))))))))
(DTypeSig false "readPage" (TyFun (TyCon "Catalog") (TyFun (TyCon "DocPage") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readPage" ((PVar "catalog") (PVar "page")) (EApp (EApp (EVar "mapErr") (EVar "damaged")) (EApp (EApp (EMethodRef "map") (EVar "Str.trimRight")) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EFieldAccess (EVar "catalog") "root")) (EFieldAccess (EVar "page") "file"))))))
(DTypeSig false "overview" (TyFun (TyCon "Catalog") (TyFun (TyApp (TyCon "List") (TyCon "DocPage")) (TyCon "String"))))
(DFunDef false "overview" ((PVar "catalog") (PVar "pages")) (EBlock (DoLet false true (PVar "isAdvanced") (ELam ((PVar "p")) (EApp (EApp (EVar "Str.contains") (ELit (LString "advanced/"))) (EFieldAccess (EVar "p") "file")))) (DoLet false false (PTuple (PVar "advanced") (PVar "guide")) (EApp (EApp (EVar "partition") (EVar "isAdvanced")) (EVar "pages"))) (DoLet false false (PVar "modules") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "StdlibModule")))) (EFieldAccess (EVar "catalog") "entries"))) (DoLet false true (PVar "line") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "- `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "short"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "title"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "Str.join") (ELit (LString "\n\n"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "# Medaka ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "catalog") "version"))) (ELit (LString ""))) (ELit (LString "Print a topic with `medaka docs <topic>`. It is one of the pages or library modules below, a library name such as `list.sortOn`, a diagnostic code such as `R-UNBOUND`, or a few words to look for.")) (ELit (LString "## Guide")) (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "line")) (EVar "guide"))) (ELit (LString "## Advanced topics")) (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "line")) (EVar "advanced"))) (ELit (LString "## Library modules")) (EApp (EApp (EVar "Str.join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "name"))) (ELit (LString "`"))))) (EVar "modules"))))))))
