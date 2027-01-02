# META
source_lines=697
stages=DESUGAR,MARK
# SOURCE
-- Self-hosted Medaka REPL (Stage 4, Phase B.9)
--
-- Behaviour:
--   * Prompt `> ` (continuation `  `) on stdout
--   * Declaration input: print `val x : T` per new binding, `type T` / `record T`
--     / `interface I` for new data/record/interface declarations
--   * Expression input: print `<value> : <type>`
--   * `:type <expr>` / `:t <expr>`: print inferred type only
--   * `:browse` / `:env`: list all user bindings sorted
--   * `:reset`: clear accumulated session state
--   * `:quit` / `:q`: exit
--   * Parse / type errors: print message, session continues
--   * Multi-line: collect until blank line when last non-empty line is indented
--     or ends with `where`
--
-- Implementation strategy (no try/catch in Medaka):
--   1. Read input with the expression and declaration grammars.
--   2. Expression input wrapped as `expr () = <src>` so parse succeeds; the
--      unit function keeps an effectful expression out of the top-level value rule
--      (L1 I2) and is applied once to run it.
--   3. Re-run pipeline (parse → desugar → resolve → typecheck → eval) on
--      prelude ++ accumulated ++ new_input each time.
--   4. Resolve errors: safe list return.  Typecheck: checkOneDiags.
--      Eval: can panic on runtime errors (same as OCaml REPL).
--
-- Known limitations:
--   * Non-parse errors lack source locations (compiler AST is location-stripped).
--   * No :load / :reload commands.

import frontend.ast.{Decl(..), DataVis(..), Ns(..), isImport}
import frontend.parser.{
  parseLocatedResult, parseResult, ParseError, parseErrorLine, parseErrorCol,
  parseErrorMessage
}
import frontend.desugar.{desugar}
import frontend.resolve.{
  ResolveWalk(..), openWalk, resolveGraph, resolvedErrors
}
import frontend.resolve_trust.{TrustClass(..), TrustClasses, ownClasses}
import types.repr.{Mono(..), Scheme(..), normalize}
import types.typecheck.{driveInputsFor, elaborateModulesWithSchemes}
import types.publish.{PubScheme(..), ppPubScheme}
import driver.interface_files.{withHeldPrelude}
import driver.diagnostics.{desugaredModPairs, loadErrorText}
import driver.stdlib_exports.{hintResErrors, stdlibExportsReader}
import driver.stage_diags.{resDiagText}
import driver.diag_text.{tcDiagText}
import driver.module_trust.{
  EntryTrust(..), entryTrust, projectTrust, stdlibOwnership
}
import driver.load_records.{LoadedDecls(..), idAndDecls}
import driver.load_error.{codedLoadErrorMessage}
import driver.parse_diag_adapter.{codedParseError}
import driver.loader.{
  JudgedLoad(..), loadProgramFilesLocatedCachedSourcesJudgedE
}
import driver.load_graph.{packageFaultsOf}
import driver.entry_file.{stdinEntry}
import driver.search_roots.{targetEntryRoots, targetSearchRoots}
import driver.profile_select.{carryManifestProfile}
import types.target_profile.{selectedProfile}
import types.private_mangle.{mangleCtorCollisionsPair}
import types.program_facts.{factsOfElab}
import eval.env.{externDeclNamesOfDecls}
import eval.eval.{evalModulesRootEnvFacts}
import eval.value.{Value(..), force}
import eval.render.{renderValue}
import eval.env.{lookupBinding}
import eval.expr.{applyValue}
import eval.externs.{externBindings, testCapableExterns}
import eval.marshal.{prim1}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}
import support.path.{canonicalOrSelf, joinPath}
import tools.doctest.{hasUseDecls}
import support.util.{contains, joinWith, startsWith, lookupAssoc}
import array.{last}
import list as L
import char.{isAlphaNumAscii}
import string.{
  split as splitString,
  stripSuffix,
  toChars,
  trimAscii,
  replaceAll,
  contains as hasSubstring,
  countOccurrences,
  repeat,
}
import frontend.name_scope.{declaredNames}

-- ── Session state ─────────────────────────────────────────────────────────
-- The declaration inputs accepted so far, each as its source text and its parse.
accumulatedRef : Ref (List (String, List Decl))
accumulatedRef = Ref []

userBindingsRef : Ref (List (String, String))
userBindingsRef = Ref []

-- What the session resolves against, set once by `initSession`: the runtime and
-- prelude declarations, and whether the session module may reference
-- internal-only externs with the class of the directory it runs in for the
-- remedy of a refusal.  `seStdlibDir` is the stdlib its imports resolve against,
-- `seParsed` the parses of the modules they loaded.
data Session = Session {
  seStdlibDir : String,
  seParsed : Ref (OrdMap (List Decl)),
  seRuntime : List Decl,
  seExterns : List (String, Value <IO>),
  sePrelude : List Decl,
  seTrust : EntryTrust,
}

sessionRef : Ref Session
sessionRef = Ref Session {
  seStdlibDir = "",
  seParsed = Ref omEmpty,
  seRuntime = [],
  seExterns = [],
  sePrelude = [],
  seTrust = EntryTrust { etTrusted = False, etClass = TrustNoProject },
}

-- The session over [runtimeDecls] and [preludeDecls] of the stdlib at
-- [stdlibDir], whose own module is
-- trusted with internal-only externs when [trust] says so (`judgeReplProject`'s
-- judgement).
export
initSession : String -> List Decl -> List Decl -> EntryTrust -> Unit
initSession stdlibDir runtimeDecls preludeDecls trust =
  sessionRef := Session {
    seStdlibDir = stdlibDir,
    seParsed = Ref omEmpty,
    seRuntime = runtimeDecls,
    seExterns = promptExterns runtimeDecls,
    sePrelude = preludeDecls,
    seTrust = trust,
  }
  accumulatedRef := []
  userBindingsRef := []

-- The externs an input may call: those `medaka test` allows, and for every other one
-- [runtimeDecls] declares and the evaluator has no value for, a value that says so when
-- it is called.
promptExterns : List Decl -> List (String, Value <IO>)
promptExterns runtimeDecls =
  let capable = testCapableExterns ()
  let given =
    omFromNames (map fst capable ++ map fst (externBindings ())) omEmpty
  let absent name = prim1 (_ =>
    panic
      "the prompt of `--engine eval` does not run the extern `\{name}`; `medaka repl` without the flag does")
  capable
    ++ map
      (name => (name, absent name))
      (filter
        (name => not (omHasKey name given))
        (externDeclNamesOfDecls runtimeDecls))

-- ── Multi-line continuation heuristic ────────────────────────────────────
endsWithKeyword : String -> String -> Bool
endsWithKeyword line kw =
  let before = map toChars (stripSuffix kw (trimAscii line))
  match before
    None => False
    Some cs => match last cs
      None => True
      Some c => not (isAlphaNumAscii c || c == '_')

filterEmpty : List String -> List String
filterEmpty lines = filter (x => trimAscii x /= "") lines

endsWithBlankLine : String -> Bool
endsWithBlankLine src =
  let len = stringLength src
  if len >= 2 then stringSlice (len - 2) len src == "\n\n" else False

export
needsMore : String -> Bool
needsMore source =
  if endsWithBlankLine source then
    False
  else
    let lines = splitString "\n" source
    let nonEmpty = filterEmpty lines
    match L.last nonEmpty
      None => False
      Some last =>
        let first = if stringLength last > 0 then stringSlice 0 1 last else ""
        first == " " || first == "\t" || endsWithKeyword last "where"

-- ── Pipeline helpers ──────────────────────────────────────────────────────
declTypeAnnotations : List Decl -> List (String, String)
declTypeAnnotations [] = []
declTypeAnnotations ((DData { dataName = n }) :: rest) =
  ("type", n) :: declTypeAnnotations rest
declTypeAnnotations ((DInterface { name = n, ... }) :: rest) =
  ("interface", n) :: declTypeAnnotations rest
declTypeAnnotations ((DAttrib _ d) :: rest) = declTypeAnnotations (d :: rest)
declTypeAnnotations (_ :: rest) = declTypeAnnotations rest

startsWithAt : String -> Bool
startsWithAt s = stringLength s > 0 && stringSlice 0 1 s == "@"

-- Filter scheme list to only new user-visible names.
userSchemes : List (String, PubScheme) ->
  List String ->
  List (String, PubScheme)
userSchemes [] _ = []
userSchemes ((n, s) :: rest) known
  | contains n known = userSchemes rest known
  | startsWithAt n = userSchemes rest known
  | otherwise = (n, s) :: userSchemes rest known

-- No module a session imports has it: a module id is a dotted path of names.
sessionModuleId : String
sessionModuleId = "$repl"

-- The walk a session line resolves under: the internal-extern guard on, the
-- session module exempt from it when [trust] says so, and the modules it imports
-- judged as [imported] says.
sessionWalk : EntryTrust -> Imported -> List Decl -> List Decl -> ResolveWalk
sessionWalk trust imported runtimeDecls preludeDecls = { openWalk runtimeDecls preludeDecls |
  rwAllowInternal = False,
  rwTrusted =
    if trust.etTrusted then
      sessionModuleId :: imported.trusted
    else
      imported.trusted,
  rwClasses = imported.classes,
}

-- The session's imports, each naming its module by the key it is loaded under;
-- the modules they load, dependency-first and desugared; the
-- ones among them that may reference internal-only externs, with every
-- module's class; and the ones the standard library owns.
public export data Imported = Imported {
  imports : List Decl,
  modules : List (String, List Decl),
  trusted : List String,
  classes : TrustClasses,
  owned : List String,
}

-- What a session that imports nothing holds.
nothingImported : EntryTrust -> Imported
nothingImported trust = Imported {
  imports = [],
  modules = [],
  trusted = [],
  classes = ownClasses trust.etClass,
  owned = [],
}

-- The modules the imports of [source] load under [roots], as a program read
-- from standard input loads them, without the entry and the prelude; the text
-- of each file read; and the declarations of [source] as the load leaves them,
-- each import naming its module by the key that module is loaded under.
export
importedModules : List String ->
  Ref (OrdMap (List Decl)) ->
  String ->
  <IO> Result String (List LoadedDecls, OrdMap String, List Decl)
importedModules roots parsed source =
  let load =
    loadProgramFilesLocatedCachedSourcesJudgedE
      (_ text => parseLocatedResult text)
      parsed
      (path => if path == stdinEntry then Some source else None)
      stdinEntry
      roots
  match load.jlResult
    Err fault => Err (codedLoadErrorMessage fault)
    Ok (modules, _) => Ok (
      filter (m => m.path /= stdinEntry && m.modId /= "core") modules,
      load.jlSources,
      flatMap (m => m.decls) (filter (m => m.path == stdinEntry) modules),
    )

-- The roots the imports of a session resolve against: the working directory's
-- project, then the stdlib at [stdlibDir].
export
importRoots : String -> <IO> List String
importRoots stdlibDir = targetEntryRoots stdlibDir stdinEntry ++ [stdlibDir]

-- What the imports among [inputs] load.
sessionImports : Session ->
  List (String, List Decl) ->
  <IO> Result String Imported
sessionImports session inputs =
  match filter ((_, decls) => hasUseDecls decls) inputs
    [] => Ok (nothingImported session.seTrust)
    importing => do
      let roots = importRoots session.seStdlibDir
      (loaded, _, entry) <- importedModules
        roots
        session.seParsed
        (joinWith "" (map fst importing))
      let pairs = map idAndDecls loaded
      let (trusted, classes) =
        projectTrust stdinEntry roots session.seStdlibDir pairs
      let (_, owned) =
        stdlibOwnership stdinEntry roots session.seStdlibDir pairs
      Ok Imported {
        imports = filter isImport entry,
        modules = desugaredModPairs loaded,
        trusted = trusted,
        classes = classes,
        owned = owned,
      }

-- The file the working directory's project is judged through: an entry there
-- that imports nothing, spelled relative as a typed `check` argument is.
replEntry : String
replEntry = "./repl"

-- The project holding the working directory, judged before the prompt as
-- `check` judges an entry there that imports nothing: [Err text] is `check`'s
-- text for the first fault of the project's packages.  Otherwise the project's
-- target profile is selected and the trust says whether the session module may
-- reference internal-only externs (the project grants `allow-internal`, or the
-- directory lies under [stdlibDir]), with the directory's class.  The faults
-- spell the entry as `replEntry`; the trust judges the same entry by its
-- absolute path, which can lie under [stdlibDir].
export
judgeReplProject : String -> <IO> Result String EntryTrust
judgeReplProject stdlibDir =
  match packageFaultsOf replEntry (targetSearchRoots stdlibDir replEntry)
    Some le => Err (loadErrorText (_ _ => []) (Some stdlibDir) "" replEntry le)
    None =>
      bestEffort
        "the package graph judged the manifest above"
        (carryManifestProfile stdlibDir replEntry)
      let trust = entryTrust (joinPath (canonicalOrSelf ".") "repl") stdlibDir
      Ok (match trust.etClass
        TrustNoProject => { trust | etClass = TrustWorkingDirectory }
        _ => trust)

-- What an input comes to: its errors, or none with the schemes of the session's
-- own names and the values the session sees.
type PipelineResult = (List String, List (String, PubScheme), List (String, Value <IO>))

-- The session with the declarations [newDecls] of the text [src] after it.
runPipeline : String -> List Decl -> <IO> PipelineResult
runPipeline src newDecls =
  let session = !sessionRef
  let inputs = !accumulatedRef ++ [(src, newDecls)]
  match sessionImports session inputs
    Err msg => ([msg], [], [])
    -- A qualified name is lowered by the import that binds its qualifier, which an
    -- earlier input may hold, so the inputs are desugared as the one module they are.
    Ok imported =>
      let written = filter (d => not (isImport d)) (flatMap snd inputs)
      runSession session imported (desugar (imported.imports ++ written))

runSession : Session -> Imported -> List Decl -> <IO> PipelineResult
runSession session imported combined =
  let preludeDecls = session.sePrelude
  let resolved =
    resolveGraph
      (sessionWalk session.seTrust imported session.seRuntime preludeDecls)
      (imported.modules ++ [(sessionModuleId, combined)])
  let resErrs =
    hintResErrors
      (stdlibExportsReader (importRoots session.seStdlibDir))
      (resolvedErrors resolved)
  match resErrs
    _ :: _ => (map resDiagText resErrs, [], [])
    [] =>
      -- One drive yields the diagnostics, the entry's own schemes and the
      -- elaborated trees.  The prelude stays whole: a session definition
      -- shadows a core name only for session code, never inside core.
      let (elab, _, allSchemes) =
        elaborateModulesWithSchemes
          (withHeldPrelude
            preludeDecls
            (driveInputsFor !selectedProfile False imported.owned))
          False
          resolved
      let tcErrs = flatMap (d => fst (snd d)) elab.erPerModule
      match tcErrs
        _ :: _ => (map tcDiagText tcErrs, [], [])
        [] =>
          let (coreM, modulesM) =
            mangleCtorCollisionsPair [] (elab.erCore, elab.erModules)
          -- The prelude is global and the session's names are the root module's:
          -- the frame is its locals, its imports and the globals, by name.
          let bindings =
            evalModulesRootEnvFacts
              (factsOfElab elab)
              session.seExterns
              coreM
              modulesM
          ([], allSchemes, bindings)

-- ── Output helpers ────────────────────────────────────────────────────────
printErr : String -> <IO> Unit
printErr msg = ePutStrLn ("<repl>: " ++ msg)

-- A parse error of text that followed [prefix] columns the user did not type
-- on its first line.
export
printParseErr : Int -> ParseError -> <IO> Unit
printParseErr prefix e =
  let line = parseErrorLine e
  let col = parseErrorCol e
  let adjusted = if line == 1 then max 0 (col - prefix) else col
  let said = codedParseError e (parseErrorMessage e)
  ePutStrLn "<repl>:\{intToString line}:\{intToString adjusted}: \{said}"

-- ── Process a declaration input ───────────────────────────────────────────
-- A top-level value binding is initialised when the program starts, and an
-- initialiser that aborts ends the process: Medaka panics are not catchable.
mayFailAtInit : Decl -> Bool
mayFailAtInit (DAttrib _ d) = mayFailAtInit d
mayFailAtInit (DFunDef _ _ [] _ _ _) = True
mayFailAtInit (DLetGroup _ _) = True
mayFailAtInit _ = False

scratchRoot : Unit -> <IO> String
scratchRoot _ = optionOr "/var/tmp/medaka-scratch" (getEnv "MEDAKA_SCRATCH")

-- A program runs its `main`, and a session's `main` is the user's to run.
definesMain : List Decl -> Bool
definesMain decls = contains "main" (declaredNames NsValue decls)

-- The session's text as the probe runs it: an input that declares `main` is
-- left out, as the blank lines that keep every later line's number.
probeSession : List (String, List Decl) -> String
probeSession inputs =
  joinWith
    ""
    (map
      ((text, decls) =>
        if definesMain decls then
          repeat (countOccurrences "\n" text) "\n"
        else
          text)
      inputs)

-- The runtime error the session plus [src] raises at startup, found by running
-- the combined source in a child [medaka] `run`; None when it starts cleanly or
-- the child cannot be set up.  The message names the line within the session
-- source, which is the only place a location survives the child's abort.  The
-- child's `main` is the probe's own, which does nothing.
initFailure : String -> String -> <IO> Option String
initFailure medaka src =
  let root = scratchRoot ()
  bestEffort
    "creating the scratch root; a missing root fails the mktemp below, which is handled"
    (runCommand "mkdir" ["-p", root])
  match runCommand "mktemp" ["-d", "\{root}/medaka_repl_XXXXXX"]
    Ok (0, out, _) =>
      let dir = trimAscii out
      let file = "\{dir}/session.mdk"
      let session = probeSession !accumulatedRef
      let failure = match writeFile file "\{session}\{src}main = ()\n"
        Ok _ => match runCommand medaka ["run", "--engine=eval", file]
          Ok (rc, _, err) =>
            if rc /= 0 && hasSubstring "runtime error" err then
              Some (trimAscii (replaceAll "\{dir}/" "" err))
            else
              None
          Err _ => None
        Err _ => None
      bestEffort
        "removing the probe's temp dir; a leftover dir is harmless"
        (runCommand "rm" ["-rf", dir])
      failure
    _ => None

processDeclParsed : String -> List Decl -> <IO> Unit
processDeclParsed src newDecls =
  match (if any mayFailAtInit newDecls && not (definesMain newDecls) then
    initFailure (executablePath ()) src
  else
    None)
    Some msg => printErr msg
    None => acceptDecls src newDecls

-- The pipeline evaluates the session, so it runs only after [initFailure]
-- found the new declarations start cleanly.
acceptDecls : String -> List Decl -> <IO> Unit
acceptDecls src newDecls =
  let (errs, allSchemes, _bindings) = runPipeline src newDecls
  match errs
    e :: _ => each printErr errs
    [] =>
      let known = map fst !userBindingsRef
      let newSchemes = userSchemes allSchemes known
      each printNewScheme newSchemes
      let typeAnns = declTypeAnnotations newDecls
      each printTypeAnn typeAnns
      accumulatedRef := !accumulatedRef ++ [(src, newDecls)]
      let newUserBindings = map schemeToBinding newSchemes
      userBindingsRef := !userBindingsRef ++ newUserBindings

printNewScheme : (String, PubScheme) -> <IO> Unit
printNewScheme (n, s) = putStrLn "val \{n} : \{ppPubScheme s}"

printTypeAnn : (String, String) -> <IO> Unit
printTypeAnn (kind, name) = putStrLn "\{kind} \{name}"

schemeToBinding : (String, PubScheme) -> (String, String)
schemeToBinding (n, s) = (n, ppPubScheme s)

-- ── Process an expression input ───────────────────────────────────────────
-- An expression is read as the body of a unit function, the source text after
-- a prefix of [replWrapLen] characters.
replWrapPrefix : String
replWrapPrefix = "expr () = "

-- The name the parsed function takes in place of the prefix's.  The `$` keeps it
-- from every name a session declares or an expression reads.
replBinderName : String
replBinderName = "$replExpr"

-- [src] read as an expression: the unit function it is the body of.
parseExpression : String -> Result ParseError (List Decl)
parseExpression src = map bound (parseResult (replWrapPrefix ++ src))
  where
    bound ((DFunDef pub _ ps body loc bid) :: rest) =
      DFunDef pub replBinderName ps body loc bid :: rest
    bound ds = ds

replWrapLen : Int
replWrapLen = stringLength replWrapPrefix

-- The scheme of the expression's value, read off the unit function's scheme: the result
-- type, with the function arrow's row as the value's forcing row.
export
replResultScheme : PubScheme -> Option PubScheme
replResultScheme published = match published.psScheme
  Forall qs es auths residual _ t => match normalize t
    TFun _ row res =>
      Some (PubScheme (Forall qs es auths residual row res) published.psContext)
    _ => None

processExprParsed : List Decl -> <IO> Unit
processExprParsed newDecls =
  let (errs, allSchemes, bindings) = runPipeline "" newDecls
  match errs
    e :: _ => each printErr errs
    [] =>
      let valOpt = lookupBinding replBinderName bindings
      let schemeOpt = lookupAssoc replBinderName allSchemes
      match (valOpt, schemeOpt)
        (Some v, Some scheme) => match replResultScheme scheme
          Some rs =>
            let vStr = renderValue display (force (applyValue (force v) VUnit))
            putStrLn "\{vStr} : \{ppPubScheme rs}"
          None => ()
        _ => ()

-- ── Process :type command ─────────────────────────────────────────────────
processTypeCmd : Int -> String -> <IO> Unit
processTypeCmd commandLen exprSrc =
  let trimmed = trimAscii exprSrc
  if trimmed == "" then
    ePutStrLn ":type requires an expression"
  else match parseExpression exprSrc
    Err e => printParseErr (replWrapLen - commandLen) e
    Ok raw => processTypeParsed raw

processTypeParsed : List Decl -> <IO> Unit
processTypeParsed newDecls =
  let (errs, allSchemes, _) = runPipeline "" newDecls
  match errs
    e :: _ => each printErr errs
    [] => match lookupAssoc replBinderName allSchemes
      Some scheme => match replResultScheme scheme
        Some rs => putStrLn (ppPubScheme rs)
        None => ()
      None => ()

-- ── Process :browse / :env command ───────────────────────────────────────
processBrowse : Unit -> <IO> Unit
processBrowse _ =
  let bindings = !userBindingsRef
  if listNull bindings then
    putStrLn "(no user-defined bindings)"
  else
    let sorted = sortByKey bindings
    each printBrowseLine sorted

printBrowseLine : (String, String) -> <IO> Unit
printBrowseLine (n, t) = putStrLn "val \{n} : \{t}"

listNull : List a -> Bool
listNull [] = True
listNull _ = False

sortByKey : List (String, String) -> List (String, String)
sortByKey [] = []
sortByKey (x :: rest) = insertSorted x (sortByKey rest)

insertSorted : (String, String) ->
  List (String, String) ->
  List (String, String)
insertSorted x [] = [x]
insertSorted (k, v) ((k2, v2) :: rest)
  | k <= k2 = (k, v) :: (k2, v2) :: rest
  | otherwise = (k2, v2) :: insertSorted (k, v) rest

-- ── Process :reset command ────────────────────────────────────────────────
processReset : Unit -> <IO> Unit
processReset _ =
  accumulatedRef := []
  userBindingsRef := []
  putStrLn "Session reset"

-- ── Meta-command dispatch ─────────────────────────────────────────────────
-- Returns False → exit the REPL loop.
processCommand : String -> <IO> Bool
processCommand cmd =
  if cmd == ":quit" || cmd == ":q" then
    False
  else if cmd == ":reset" then
    processReset ()
    True
  else if cmd == ":browse" || cmd == ":env" then
    processBrowse ()
    True
  else if startsWith ":type" cmd then
    let rest = stringSlice 5 (stringLength cmd) cmd
    processTypeCmd 5 rest
    True
  else if startsWith ":t " cmd then
    let rest = stringSlice 3 (stringLength cmd) cmd
    processTypeCmd 3 rest
    True
  else
    ePutStrLn
      ("Unknown command: " ++ cmd ++ " (try :browse, :type, :reset, :quit)")
    True

-- ── Main REPL loop ────────────────────────────────────────────────────────
export
replLoop : Unit -> <IO> Unit
replLoop _ =
  putStrLn "medaka repl (:quit to exit, :reset to clear session)"
  replLoopGo "" False

replLoopGo : String -> Bool -> <IO> Unit
replLoopGo buf cont =
  putStr (if cont then "  " else "> ")
  match readLineOpt ()
    None => ()
    Some line =>
      let newBuf = "\{buf}\{line}\n"
      if not cont then
        let trimmed = trimAscii line
        if stringLength trimmed > 0 && stringSlice 0 1 trimmed == ":" then
          let keepGoing = processCommand trimmed
          if keepGoing then replLoopGo "" False
        else if needsMore newBuf then
          replLoopGo newBuf True
        else
          dispatchInput newBuf
          replLoopGo "" False
      else if needsMore newBuf then
        replLoopGo newBuf True
      else
        dispatchInput newBuf
        replLoopGo "" False

dispatchInput : String -> <IO> Unit
dispatchInput src =
  let trimmed = trimAscii src
  if trimmed == "" then
    ()
  else
    -- A bare annotation such as `x : Int` is also a file-level signature.
    -- At the prompt it requests the value of the annotated expression.
    let expression = parseExpression src
    match expression
      Ok [expr] => processExprParsed [expr]
      _ => match parseResult src
        Ok [] => ()
        Ok decls => processDeclParsed src decls
        Err declError => match expression
          Err exprError => printInputError declError exprError
          _ => printParseErr 0 declError

printInputError : ParseError -> ParseError -> <IO> Unit
printInputError declError exprError =
  let declLine = parseErrorLine declError
  let exprLine = parseErrorLine exprError
  let prefix = if exprLine == 1 then replWrapLen else 0
  let exprCol = parseErrorCol exprError - prefix
  if declLine > exprLine
    || declLine == exprLine && parseErrorCol declError > exprCol then
    printParseErr 0 declError
  else
    printParseErr replWrapLen exprError

-- ── String utilities ──────────────────────────────────────────────────────
-- Trimming is `string.trimAscii` (imported above).
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "DataVis" true) (mem "Ns" true) (mem "isImport" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false) (mem "parseResult" false) (mem "ParseError" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" true) (mem "openWalk" false) (mem "resolveGraph" false) (mem "resolvedErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" true) (mem "TrustClasses" false) (mem "ownClasses" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "elaborateModulesWithSchemes" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "ppPubScheme" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "withHeldPrelude" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "desugaredModPairs" false) (mem "loadErrorText" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrors" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "resDiagText" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "tcDiagText" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "EntryTrust" true) (mem "entryTrust" false) (mem "projectTrust" false) (mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "codedLoadErrorMessage" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "codedParseError" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "JudgedLoad" true) (mem "loadProgramFilesLocatedCachedSourcesJudgedE" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisionsPair" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("eval" "env") ((mem "externDeclNamesOfDecls" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesRootEnvFacts" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "force" false))))
(DUse false (UseGroup ("eval" "render") ((mem "renderValue" false))))
(DUse false (UseGroup ("eval" "env") ((mem "lookupBinding" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "applyValue" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "externBindings" false) (mem "testCapableExterns" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "prim1" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "hasUseDecls" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "joinWith" false) (mem "startsWith" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("array") ((mem "last" false))))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false))))
(DUse false (UseGroup ("string") ((mem "split" false "splitString") (mem "stripSuffix" false) (mem "toChars" false) (mem "trimAscii" false) (mem "replaceAll" false) (mem "contains" false "hasSubstring") (mem "countOccurrences" false) (mem "repeat" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredNames" false))))
(DTypeSig false "accumulatedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "accumulatedRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "userBindingsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "userBindingsRef" () (EApp (EVar "Ref") (EListLit)))
(DData Private "Session" () ((variant "Session" (ConNamed (field "seStdlibDir" (TyCon "String")) (field "seParsed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "seRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "seExterns" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))) (field "sePrelude" (TyApp (TyCon "List") (TyCon "Decl"))) (field "seTrust" (TyCon "EntryTrust"))))) ())
(DTypeSig false "sessionRef" (TyApp (TyCon "Ref") (TyCon "Session")))
(DFunDef false "sessionRef" () (EApp (EVar "Ref") (ERecordCreate "Session" ((fa "seStdlibDir" (ELit (LString ""))) (fa "seParsed" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "seRuntime" (EListLit)) (fa "seExterns" (EListLit)) (fa "sePrelude" (EListLit)) (fa "seTrust" (ERecordCreate "EntryTrust" ((fa "etTrusted" (EVar "False")) (fa "etClass" (EVar "TrustNoProject")))))))))
(DTypeSig true "initSession" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "EntryTrust") (TyCon "Unit"))))))
(DFunDef false "initSession" ((PVar "stdlibDir") (PVar "runtimeDecls") (PVar "preludeDecls") (PVar "trust")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sessionRef")) (ERecordCreate "Session" ((fa "seStdlibDir" (EVar "stdlibDir")) (fa "seParsed" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "seRuntime" (EVar "runtimeDecls")) (fa "seExterns" (EApp (EVar "promptExterns") (EVar "runtimeDecls"))) (fa "sePrelude" (EVar "preludeDecls")) (fa "seTrust" (EVar "trust")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "accumulatedRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "userBindingsRef")) (EListLit)))))
(DTypeSig false "promptExterns" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "promptExterns" ((PVar "runtimeDecls")) (EBlock (DoLet false false (PVar "capable") (EApp (EVar "testCapableExterns") (ELit LUnit))) (DoLet false false (PVar "given") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "capable")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "externBindings") (ELit LUnit))))) (EVar "omEmpty"))) (DoLet false true (PVar "absent") (ELam ((PVar "name")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "the prompt of `--engine eval` does not run the extern `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; `medaka repl` without the flag does")))))))) (DoExpr (EBinOp "++" (EVar "capable") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "absent") (EVar "name"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "given"))))) (EApp (EVar "externDeclNamesOfDecls") (EVar "runtimeDecls"))))))))
(DTypeSig false "endsWithKeyword" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsWithKeyword" ((PVar "line") (PVar "kw")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "map") (EVar "toChars")) (EApp (EApp (EVar "stripSuffix") (EVar "kw")) (EApp (EVar "trimAscii") (EVar "line"))))) (DoExpr (EMatch (EVar "before") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "cs")) () (EMatch (EApp (EVar "last") (EVar "cs")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_"))))))))))))
(DTypeSig false "filterEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "filterEmpty" ((PVar "lines")) (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "x")) (ELit (LString ""))))) (EVar "lines")))
(DTypeSig false "endsWithBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsWithBlankLine" ((PVar "src")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "stringLength") (EVar "src"))) (DoExpr (EIf (EBinOp ">=" (EVar "len") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "len") (ELit (LInt 2)))) (EVar "len")) (EVar "src")) (ELit (LString "\n\n"))) (EVar "False")))))
(DTypeSig true "needsMore" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "needsMore" ((PVar "source")) (EIf (EApp (EVar "endsWithBlankLine") (EVar "source")) (EVar "False") (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "splitString") (ELit (LString "\n"))) (EVar "source"))) (DoLet false false (PVar "nonEmpty") (EApp (EVar "filterEmpty") (EVar "lines"))) (DoExpr (EMatch (EApp (EVar "L.last") (EVar "nonEmpty")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "last")) () (EBlock (DoLet false false (PVar "first") (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "last")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "last")) (ELit (LString "")))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LString " "))) (EBinOp "==" (EVar "first") (ELit (LString "\t")))) (EApp (EApp (EVar "endsWithKeyword") (EVar "last")) (ELit (LString "where"))))))))))))
(DTypeSig false "declTypeAnnotations" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declTypeAnnotations" ((PList)) (EListLit))
(DFunDef false "declTypeAnnotations" ((PCons (PRec "DData" ((rf "dataName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (ETuple (ELit (LString "type")) (EVar "n")) (EApp (EVar "declTypeAnnotations") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons (PRec "DInterface" ((rf "name" (PVar "n"))) true) (PVar "rest"))) (EBinOp "::" (ETuple (ELit (LString "interface")) (EVar "n")) (EApp (EVar "declTypeAnnotations") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "declTypeAnnotations") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons PWild (PVar "rest"))) (EApp (EVar "declTypeAnnotations") (EVar "rest")))
(DTypeSig false "startsWithAt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithAt" ((PVar "s")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "@")))))
(DTypeSig false "userSchemes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "userSchemes" ((PList) PWild) (EListLit))
(DFunDef false "userSchemes" ((PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest")) (PVar "known")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "known")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known")) (EIf (EApp (EVar "startsWithAt") (EVar "n")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "n") (EVar "s")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "sessionModuleId" (TyCon "String"))
(DFunDef false "sessionModuleId" () (ELit (LString "$repl")))
(DTypeSig false "sessionWalk" (TyFun (TyCon "EntryTrust") (TyFun (TyCon "Imported") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolveWalk"))))))
(DFunDef false "sessionWalk" ((PVar "trust") (PVar "imported") (PVar "runtimeDecls") (PVar "preludeDecls")) (ERecordUpdate (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "preludeDecls")) ((fa "rwAllowInternal" (EVar "False")) (fa "rwTrusted" (EIf (EFieldAccess (EVar "trust") "etTrusted") (EBinOp "::" (EVar "sessionModuleId") (EFieldAccess (EVar "imported") "trusted")) (EFieldAccess (EVar "imported") "trusted"))) (fa "rwClasses" (EFieldAccess (EVar "imported") "classes")))))
(DData Public "Imported" () ((variant "Imported" (ConNamed (field "imports" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "trusted" (TyApp (TyCon "List") (TyCon "String"))) (field "classes" (TyCon "TrustClasses")) (field "owned" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "nothingImported" (TyFun (TyCon "EntryTrust") (TyCon "Imported")))
(DFunDef false "nothingImported" ((PVar "trust")) (ERecordCreate "Imported" ((fa "imports" (EListLit)) (fa "modules" (EListLit)) (fa "trusted" (EListLit)) (fa "classes" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass"))) (fa "owned" (EListLit)))))
(DTypeSig true "importedModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "importedModules" ((PVar "roots") (PVar "parsed") (PVar "source")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (ELam (PWild (PVar "text")) (EApp (EVar "parseLocatedResult") (EVar "text")))) (EVar "parsed")) (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "Some") (EVar "source")) (EVar "None")))) (EVar "stdinEntry")) (EVar "roots"))) (DoExpr (EMatch (EFieldAccess (EVar "load") "jlResult") (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "codedLoadErrorMessage") (EVar "fault")))) (arm (PCon "Ok" (PTuple (PVar "modules") PWild)) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "m") "path") (EVar "stdinEntry")) (EBinOp "/=" (EFieldAccess (EVar "m") "modId") (ELit (LString "core")))))) (EVar "modules")) (EFieldAccess (EVar "load") "jlSources") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "decls"))) (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "path") (EVar "stdinEntry")))) (EVar "modules"))))))))))
(DTypeSig true "importRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importRoots" ((PVar "stdlibDir")) (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "stdinEntry")) (EListLit (EVar "stdlibDir"))))
(DTypeSig false "sessionImports" (TyFun (TyCon "Session") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Imported"))))))
(DFunDef false "sessionImports" ((PVar "session") (PVar "inputs")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EVar "hasUseDecls") (EVar "decls")))) (EVar "inputs")) (arm (PList) () (EApp (EVar "Ok") (EApp (EVar "nothingImported") (EFieldAccess (EVar "session") "seTrust")))) (arm (PVar "importing") () (ELet false (PVar "roots") (EApp (EVar "importRoots") (EFieldAccess (EVar "session") "seStdlibDir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "importedModules") (EVar "roots")) (EFieldAccess (EVar "session") "seParsed")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "importing"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "loaded") PWild (PVar "entry")) () (ELet false (PVar "pairs") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "loaded")) (ELet false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "stdinEntry")) (EVar "roots")) (EFieldAccess (EVar "session") "seStdlibDir")) (EVar "pairs")) (ELet false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "stdinEntry")) (EVar "roots")) (EFieldAccess (EVar "session") "seStdlibDir")) (EVar "pairs")) (EApp (EVar "Ok") (ERecordCreate "Imported" ((fa "imports" (EApp (EApp (EVar "filter") (EVar "isImport")) (EVar "entry"))) (fa "modules" (EApp (EVar "desugaredModPairs") (EVar "loaded"))) (fa "trusted" (EVar "trusted")) (fa "classes" (EVar "classes")) (fa "owned" (EVar "owned"))))))))))))))))
(DTypeSig false "replEntry" (TyCon "String"))
(DFunDef false "replEntry" () (ELit (LString "./repl")))
(DTypeSig true "judgeReplProject" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryTrust")))))
(DFunDef false "judgeReplProject" ((PVar "stdlibDir")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "replEntry")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "replEntry"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorText") (ELam (PWild PWild) (EListLit))) (EApp (EVar "Some") (EVar "stdlibDir"))) (ELit (LString ""))) (EVar "replEntry")) (EVar "le")))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "replEntry")))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "entryTrust") (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (ELit (LString "repl")))) (EVar "stdlibDir"))) (DoExpr (EApp (EVar "Ok") (EMatch (EFieldAccess (EVar "trust") "etClass") (arm (PCon "TrustNoProject") () (ERecordUpdate (EVar "trust") ((fa "etClass" (EVar "TrustWorkingDirectory"))))) (arm PWild () (EVar "trust")))))))))
(DTypeAlias false "PipelineResult" () (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DTypeSig false "runPipeline" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "PipelineResult")))))
(DFunDef false "runPipeline" ((PVar "src") (PVar "newDecls")) (EBlock (DoLet false false (PVar "session") (EUnOp "!" (EVar "sessionRef"))) (DoLet false false (PVar "inputs") (EBinOp "++" (EUnOp "!" (EVar "accumulatedRef")) (EListLit (ETuple (EVar "src") (EVar "newDecls"))))) (DoExpr (EMatch (EApp (EApp (EVar "sessionImports") (EVar "session")) (EVar "inputs")) (arm (PCon "Err" (PVar "msg")) () (ETuple (EListLit (EVar "msg")) (EListLit) (EListLit))) (arm (PCon "Ok" (PVar "imported")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "d"))))) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "inputs")))) (DoExpr (EApp (EApp (EApp (EVar "runSession") (EVar "session")) (EVar "imported")) (EApp (EVar "desugar") (EBinOp "++" (EFieldAccess (EVar "imported") "imports") (EVar "written")))))))))))
(DTypeSig false "runSession" (TyFun (TyCon "Session") (TyFun (TyCon "Imported") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "PipelineResult"))))))
(DFunDef false "runSession" ((PVar "session") (PVar "imported") (PVar "combined")) (EBlock (DoLet false false (PVar "preludeDecls") (EFieldAccess (EVar "session") "sePrelude")) (DoLet false false (PVar "resolved") (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EApp (EApp (EVar "sessionWalk") (EFieldAccess (EVar "session") "seTrust")) (EVar "imported")) (EFieldAccess (EVar "session") "seRuntime")) (EVar "preludeDecls"))) (EBinOp "++" (EFieldAccess (EVar "imported") "modules") (EListLit (ETuple (EVar "sessionModuleId") (EVar "combined")))))) (DoLet false false (PVar "resErrs") (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EApp (EVar "importRoots") (EFieldAccess (EVar "session") "seStdlibDir")))) (EApp (EVar "resolvedErrors") (EVar "resolved")))) (DoExpr (EMatch (EVar "resErrs") (arm (PCons PWild PWild) () (ETuple (EApp (EApp (EVar "map") (EVar "resDiagText")) (EVar "resErrs")) (EListLit) (EListLit))) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "elab") PWild (PVar "allSchemes")) (EApp (EApp (EApp (EVar "elaborateModulesWithSchemes") (EApp (EApp (EVar "withHeldPrelude") (EVar "preludeDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EFieldAccess (EVar "imported") "owned")))) (EVar "False")) (EVar "resolved"))) (DoLet false false (PVar "tcErrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "d"))))) (EFieldAccess (EVar "elab") "erPerModule"))) (DoExpr (EMatch (EVar "tcErrs") (arm (PCons PWild PWild) () (ETuple (EApp (EApp (EVar "map") (EVar "tcDiagText")) (EVar "tcErrs")) (EListLit) (EListLit))) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "coreM") (PVar "modulesM")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EFieldAccess (EVar "elab") "erCore") (EFieldAccess (EVar "elab") "erModules")))) (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EApp (EVar "factsOfElab") (EVar "elab"))) (EFieldAccess (EVar "session") "seExterns")) (EVar "coreM")) (EVar "modulesM"))) (DoExpr (ETuple (EListLit) (EVar "allSchemes") (EVar "bindings")))))))))))))
(DTypeSig false "printErr" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printErr" ((PVar "msg")) (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "<repl>: ")) (EVar "msg"))))
(DTypeSig true "printParseErr" (TyFun (TyCon "Int") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printParseErr" ((PVar "prefix") (PVar "e")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "parseErrorLine") (EVar "e"))) (DoLet false false (PVar "col") (EApp (EVar "parseErrorCol") (EVar "e"))) (DoLet false false (PVar "adjusted") (EIf (EBinOp "==" (EVar "line") (ELit (LInt 1))) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "col") (EVar "prefix"))) (EVar "col"))) (DoLet false false (PVar "said") (EApp (EApp (EVar "codedParseError") (EVar "e")) (EApp (EVar "parseErrorMessage") (EVar "e")))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<repl>:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "adjusted")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))))))
(DTypeSig false "mayFailAtInit" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "mayFailAtInit" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "mayFailAtInit") (EVar "d")))
(DFunDef false "mayFailAtInit" ((PCon "DFunDef" PWild PWild (PList) PWild PWild PWild)) (EVar "True"))
(DFunDef false "mayFailAtInit" ((PCon "DLetGroup" PWild PWild)) (EVar "True"))
(DFunDef false "mayFailAtInit" (PWild) (EVar "False"))
(DTypeSig false "scratchRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "scratchRoot" (PWild) (EApp (EApp (EVar "optionOr") (ELit (LString "/var/tmp/medaka-scratch"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SCRATCH")))))
(DTypeSig false "definesMain" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "definesMain" ((PVar "decls")) (EApp (EApp (EVar "contains") (ELit (LString "main"))) (EApp (EApp (EVar "declaredNames") (EVar "NsValue")) (EVar "decls"))))
(DTypeSig false "probeSession" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "probeSession" ((PVar "inputs")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "text") (PVar "decls"))) (EIf (EApp (EVar "definesMain") (EVar "decls")) (EApp (EApp (EVar "repeat") (EApp (EApp (EVar "countOccurrences") (ELit (LString "\n"))) (EVar "text"))) (ELit (LString "\n"))) (EVar "text")))) (EVar "inputs"))))
(DTypeSig false "initFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "initFailure" ((PVar "medaka") (PVar "src")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "scratchRoot") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "creating the scratch root; a missing root fails the mktemp below, which is handled"))) (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "root"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka_repl_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out"))) (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/session.mdk")))) (DoLet false false (PVar "session") (EApp (EVar "probeSession") (EUnOp "!" (EVar "accumulatedRef")))) (DoLet false false (PVar "failure") (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "session"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "src"))) (ELit (LString "main = ()\n")))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EListLit (ELit (LString "run")) (ELit (LString "--engine=eval")) (EVar "file"))) (arm (PCon "Ok" (PTuple (PVar "rc") PWild (PVar "err"))) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rc") (ELit (LInt 0))) (EApp (EApp (EVar "hasSubstring") (ELit (LString "runtime error"))) (EVar "err"))) (EApp (EVar "Some") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (ELit (LString ""))) (EVar "err")))) (EVar "None"))) (arm (PCon "Err" PWild) () (EVar "None")))) (arm (PCon "Err" PWild) () (EVar "None")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the probe's temp dir; a leftover dir is harmless"))) (EApp (EApp (EVar "runCommand") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir"))))) (DoExpr (EVar "failure")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "processDeclParsed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "processDeclParsed" ((PVar "src") (PVar "newDecls")) (EMatch (EIf (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "mayFailAtInit")) (EVar "newDecls")) (EApp (EVar "not") (EApp (EVar "definesMain") (EVar "newDecls")))) (EApp (EApp (EVar "initFailure") (EApp (EVar "executablePath") (ELit LUnit))) (EVar "src")) (EVar "None")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "printErr") (EVar "msg"))) (arm (PCon "None") () (EApp (EApp (EVar "acceptDecls") (EVar "src")) (EVar "newDecls")))))
(DTypeSig false "acceptDecls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "acceptDecls" ((PVar "src") (PVar "newDecls")) (EBlock (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") (PVar "_bindings")) (EApp (EApp (EVar "runPipeline") (EVar "src")) (EVar "newDecls"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "each") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "map") (EVar "fst")) (EUnOp "!" (EVar "userBindingsRef")))) (DoLet false false (PVar "newSchemes") (EApp (EApp (EVar "userSchemes") (EVar "allSchemes")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "each") (EVar "printNewScheme")) (EVar "newSchemes"))) (DoLet false false (PVar "typeAnns") (EApp (EVar "declTypeAnnotations") (EVar "newDecls"))) (DoExpr (EApp (EApp (EVar "each") (EVar "printTypeAnn")) (EVar "typeAnns"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "accumulatedRef")) (EBinOp "++" (EUnOp "!" (EVar "accumulatedRef")) (EListLit (ETuple (EVar "src") (EVar "newDecls")))))) (DoLet false false (PVar "newUserBindings") (EApp (EApp (EVar "map") (EVar "schemeToBinding")) (EVar "newSchemes"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "userBindingsRef")) (EBinOp "++" (EUnOp "!" (EVar "userBindingsRef")) (EVar "newUserBindings"))))))))))
(DTypeSig false "printNewScheme" (TyFun (TyTuple (TyCon "String") (TyCon "PubScheme")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printNewScheme" ((PTuple (PVar "n") (PVar "s"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EVar "s")))) (ELit (LString "")))))
(DTypeSig false "printTypeAnn" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printTypeAnn" ((PTuple (PVar "kind") (PVar "name"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "schemeToBinding" (TyFun (TyTuple (TyCon "String") (TyCon "PubScheme")) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "schemeToBinding" ((PTuple (PVar "n") (PVar "s"))) (ETuple (EVar "n") (EApp (EVar "ppPubScheme") (EVar "s"))))
(DTypeSig false "replWrapPrefix" (TyCon "String"))
(DFunDef false "replWrapPrefix" () (ELit (LString "expr () = ")))
(DTypeSig false "replBinderName" (TyCon "String"))
(DFunDef false "replBinderName" () (ELit (LString "$replExpr")))
(DTypeSig false "parseExpression" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "parseExpression" ((PVar "src")) (ELetGroup ((lgb "bound" (clause ((PCons (PCon "DFunDef" (PVar "pub") PWild (PVar "ps") (PVar "body") (PVar "loc") (PVar "bid")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "replBinderName")) (EVar "ps")) (EVar "body")) (EVar "loc")) (EVar "bid")) (EVar "rest"))) (clause ((PVar "ds")) (EVar "ds")))) (EApp (EApp (EVar "map") (EVar "bound")) (EApp (EVar "parseResult") (EBinOp "++" (EVar "replWrapPrefix") (EVar "src"))))))
(DTypeSig false "replWrapLen" (TyCon "Int"))
(DFunDef false "replWrapLen" () (EApp (EVar "stringLength") (EVar "replWrapPrefix")))
(DTypeSig true "replResultScheme" (TyFun (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "PubScheme"))))
(DFunDef false "replResultScheme" ((PVar "published")) (EMatch (EFieldAccess (EVar "published") "psScheme") (arm (PCon "Forall" (PVar "qs") (PVar "es") (PVar "auths") (PVar "residual") PWild (PVar "t")) () (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "res")) () (EApp (EVar "Some") (EApp (EApp (EVar "PubScheme") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "qs")) (EVar "es")) (EVar "auths")) (EVar "residual")) (EVar "row")) (EVar "res"))) (EFieldAccess (EVar "published") "psContext")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "processExprParsed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processExprParsed" ((PVar "newDecls")) (EBlock (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") (PVar "bindings")) (EApp (EApp (EVar "runPipeline") (ELit (LString ""))) (EVar "newDecls"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "each") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EBlock (DoLet false false (PVar "valOpt") (EApp (EApp (EVar "lookupBinding") (EVar "replBinderName")) (EVar "bindings"))) (DoLet false false (PVar "schemeOpt") (EApp (EApp (EVar "lookupAssoc") (EVar "replBinderName")) (EVar "allSchemes"))) (DoExpr (EMatch (ETuple (EVar "valOpt") (EVar "schemeOpt")) (arm (PTuple (PCon "Some" (PVar "v")) (PCon "Some" (PVar "scheme"))) () (EMatch (EApp (EVar "replResultScheme") (EVar "scheme")) (arm (PCon "Some" (PVar "rs")) () (EBlock (DoLet false false (PVar "vStr") (EApp (EApp (EVar "renderValue") (EVar "display")) (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "vStr"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EVar "rs")))) (ELit (LString ""))))))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit))))))))))
(DTypeSig false "processTypeCmd" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "processTypeCmd" ((PVar "commandLen") (PVar "exprSrc")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "exprSrc"))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (EApp (EVar "ePutStrLn") (ELit (LString ":type requires an expression"))) (EMatch (EApp (EVar "parseExpression") (EVar "exprSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "printParseErr") (EBinOp "-" (EVar "replWrapLen") (EVar "commandLen"))) (EVar "e"))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EVar "processTypeParsed") (EVar "raw"))))))))
(DTypeSig false "processTypeParsed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processTypeParsed" ((PVar "newDecls")) (EBlock (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") PWild) (EApp (EApp (EVar "runPipeline") (ELit (LString ""))) (EVar "newDecls"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "each") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "replBinderName")) (EVar "allSchemes")) (arm (PCon "Some" (PVar "scheme")) () (EMatch (EApp (EVar "replResultScheme") (EVar "scheme")) (arm (PCon "Some" (PVar "rs")) () (EApp (EVar "putStrLn") (EApp (EVar "ppPubScheme") (EVar "rs")))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit))))))))
(DTypeSig false "processBrowse" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processBrowse" (PWild) (EBlock (DoLet false false (PVar "bindings") (EUnOp "!" (EVar "userBindingsRef"))) (DoExpr (EIf (EApp (EVar "listNull") (EVar "bindings")) (EApp (EVar "putStrLn") (ELit (LString "(no user-defined bindings)"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "sortByKey") (EVar "bindings"))) (DoExpr (EApp (EApp (EVar "each") (EVar "printBrowseLine")) (EVar "sorted"))))))))
(DTypeSig false "printBrowseLine" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printBrowseLine" ((PTuple (PVar "n") (PVar "t"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "")))))
(DTypeSig false "listNull" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "listNull" ((PList)) (EVar "True"))
(DFunDef false "listNull" (PWild) (EVar "False"))
(DTypeSig false "sortByKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "sortByKey" ((PList)) (EListLit))
(DFunDef false "sortByKey" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "insertSorted") (EVar "x")) (EApp (EVar "sortByKey") (EVar "rest"))))
(DTypeSig false "insertSorted" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "insertSorted" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertSorted" ((PTuple (PVar "k") (PVar "v")) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "rest"))) (EIf (EBinOp "<=" (EVar "k") (EVar "k2")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EApp (EApp (EVar "insertSorted") (ETuple (EVar "k") (EVar "v"))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "processReset" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processReset" (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "accumulatedRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "userBindingsRef")) (EListLit))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "Session reset"))))))
(DTypeSig false "processCommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "processCommand" ((PVar "cmd")) (EIf (EBinOp "||" (EBinOp "==" (EVar "cmd") (ELit (LString ":quit"))) (EBinOp "==" (EVar "cmd") (ELit (LString ":q")))) (EVar "False") (EIf (EBinOp "==" (EVar "cmd") (ELit (LString ":reset"))) (EBlock (DoExpr (EApp (EVar "processReset") (ELit LUnit))) (DoExpr (EVar "True"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "cmd") (ELit (LString ":browse"))) (EBinOp "==" (EVar "cmd") (ELit (LString ":env")))) (EBlock (DoExpr (EApp (EVar "processBrowse") (ELit LUnit))) (DoExpr (EVar "True"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":type"))) (EVar "cmd")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (EApp (EVar "stringLength") (EVar "cmd"))) (EVar "cmd"))) (DoExpr (EApp (EApp (EVar "processTypeCmd") (ELit (LInt 5))) (EVar "rest"))) (DoExpr (EVar "True"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":t "))) (EVar "cmd")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EApp (EVar "stringLength") (EVar "cmd"))) (EVar "cmd"))) (DoExpr (EApp (EApp (EVar "processTypeCmd") (ELit (LInt 3))) (EVar "rest"))) (DoExpr (EVar "True"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Unknown command: ")) (EVar "cmd")) (ELit (LString " (try :browse, :type, :reset, :quit)"))))) (DoExpr (EVar "True")))))))))
(DTypeSig true "replLoop" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "replLoop" (PWild) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka repl (:quit to exit, :reset to clear session)")))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))
(DTypeSig false "replLoopGo" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "replLoopGo" ((PVar "buf") (PVar "cont")) (EBlock (DoExpr (EApp (EVar "putStr") (EIf (EVar "cont") (ELit (LString "  ")) (ELit (LString "> "))))) (DoExpr (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PVar "newBuf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "buf"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "\n")))) (DoExpr (EIf (EApp (EVar "not") (EVar "cont")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "trimmed")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "trimmed")) (ELit (LString ":")))) (EBlock (DoLet false false (PVar "keepGoing") (EApp (EVar "processCommand") (EVar "trimmed"))) (DoExpr (EIf (EVar "keepGoing") (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")) (ELit LUnit)))) (EIf (EApp (EVar "needsMore") (EVar "newBuf")) (EApp (EApp (EVar "replLoopGo") (EVar "newBuf")) (EVar "True")) (EBlock (DoExpr (EApp (EVar "dispatchInput") (EVar "newBuf"))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))))) (EIf (EApp (EVar "needsMore") (EVar "newBuf")) (EApp (EApp (EVar "replLoopGo") (EVar "newBuf")) (EVar "True")) (EBlock (DoExpr (EApp (EVar "dispatchInput") (EVar "newBuf"))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))))))))))
(DTypeSig false "dispatchInput" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dispatchInput" ((PVar "src")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (ELit LUnit) (EBlock (DoLet false false (PVar "expression") (EApp (EVar "parseExpression") (EVar "src"))) (DoExpr (EMatch (EVar "expression") (arm (PCon "Ok" (PList (PVar "expr"))) () (EApp (EVar "processExprParsed") (EListLit (EVar "expr")))) (arm PWild () (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Ok" (PList)) () (ELit LUnit)) (arm (PCon "Ok" (PVar "decls")) () (EApp (EApp (EVar "processDeclParsed") (EVar "src")) (EVar "decls"))) (arm (PCon "Err" (PVar "declError")) () (EMatch (EVar "expression") (arm (PCon "Err" (PVar "exprError")) () (EApp (EApp (EVar "printInputError") (EVar "declError")) (EVar "exprError"))) (arm PWild () (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "declError"))))))))))))))
(DTypeSig false "printInputError" (TyFun (TyCon "ParseError") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printInputError" ((PVar "declError") (PVar "exprError")) (EBlock (DoLet false false (PVar "declLine") (EApp (EVar "parseErrorLine") (EVar "declError"))) (DoLet false false (PVar "exprLine") (EApp (EVar "parseErrorLine") (EVar "exprError"))) (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "exprLine") (ELit (LInt 1))) (EVar "replWrapLen") (ELit (LInt 0)))) (DoLet false false (PVar "exprCol") (EBinOp "-" (EApp (EVar "parseErrorCol") (EVar "exprError")) (EVar "prefix"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">" (EVar "declLine") (EVar "exprLine")) (EBinOp "&&" (EBinOp "==" (EVar "declLine") (EVar "exprLine")) (EBinOp ">" (EApp (EVar "parseErrorCol") (EVar "declError")) (EVar "exprCol")))) (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "declError")) (EApp (EApp (EVar "printParseErr") (EVar "replWrapLen")) (EVar "exprError"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "DataVis" true) (mem "Ns" true) (mem "isImport" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false) (mem "parseResult" false) (mem "ParseError" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" true) (mem "openWalk" false) (mem "resolveGraph" false) (mem "resolvedErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClass" true) (mem "TrustClasses" false) (mem "ownClasses" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "elaborateModulesWithSchemes" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "ppPubScheme" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "withHeldPrelude" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "desugaredModPairs" false) (mem "loadErrorText" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrors" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "resDiagText" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "tcDiagText" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "EntryTrust" true) (mem "entryTrust" false) (mem "projectTrust" false) (mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "codedLoadErrorMessage" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "codedParseError" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "JudgedLoad" true) (mem "loadProgramFilesLocatedCachedSourcesJudgedE" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "entry_file") ((mem "stdinEntry" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisionsPair" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("eval" "env") ((mem "externDeclNamesOfDecls" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesRootEnvFacts" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "force" false))))
(DUse false (UseGroup ("eval" "render") ((mem "renderValue" false))))
(DUse false (UseGroup ("eval" "env") ((mem "lookupBinding" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "applyValue" false))))
(DUse false (UseGroup ("eval" "externs") ((mem "externBindings" false) (mem "testCapableExterns" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "prim1" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "hasUseDecls" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "joinWith" false) (mem "startsWith" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("array") ((mem "last" false))))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false))))
(DUse false (UseGroup ("string") ((mem "split" false "splitString") (mem "stripSuffix" false) (mem "toChars" false) (mem "trimAscii" false) (mem "replaceAll" false) (mem "contains" false "hasSubstring") (mem "countOccurrences" false) (mem "repeat" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredNames" false))))
(DTypeSig false "accumulatedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "accumulatedRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "userBindingsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "userBindingsRef" () (EApp (EVar "Ref") (EListLit)))
(DData Private "Session" () ((variant "Session" (ConNamed (field "seStdlibDir" (TyCon "String")) (field "seParsed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "seRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "seExterns" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))) (field "sePrelude" (TyApp (TyCon "List") (TyCon "Decl"))) (field "seTrust" (TyCon "EntryTrust"))))) ())
(DTypeSig false "sessionRef" (TyApp (TyCon "Ref") (TyCon "Session")))
(DFunDef false "sessionRef" () (EApp (EVar "Ref") (ERecordCreate "Session" ((fa "seStdlibDir" (ELit (LString ""))) (fa "seParsed" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "seRuntime" (EListLit)) (fa "seExterns" (EListLit)) (fa "sePrelude" (EListLit)) (fa "seTrust" (ERecordCreate "EntryTrust" ((fa "etTrusted" (EVar "False")) (fa "etClass" (EVar "TrustNoProject")))))))))
(DTypeSig true "initSession" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "EntryTrust") (TyCon "Unit"))))))
(DFunDef false "initSession" ((PVar "stdlibDir") (PVar "runtimeDecls") (PVar "preludeDecls") (PVar "trust")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sessionRef")) (ERecordCreate "Session" ((fa "seStdlibDir" (EVar "stdlibDir")) (fa "seParsed" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "seRuntime" (EVar "runtimeDecls")) (fa "seExterns" (EApp (EVar "promptExterns") (EVar "runtimeDecls"))) (fa "sePrelude" (EVar "preludeDecls")) (fa "seTrust" (EVar "trust")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "accumulatedRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "userBindingsRef")) (EListLit)))))
(DTypeSig false "promptExterns" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DFunDef false "promptExterns" ((PVar "runtimeDecls")) (EBlock (DoLet false false (PVar "capable") (EApp (EVar "testCapableExterns") (ELit LUnit))) (DoLet false false (PVar "given") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "capable")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "externBindings") (ELit LUnit))))) (EVar "omEmpty"))) (DoLet false true (PVar "absent") (ELam ((PVar "name")) (EApp (EVar "prim1") (ELam (PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "the prompt of `--engine eval` does not run the extern `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; `medaka repl` without the flag does")))))))) (DoExpr (EBinOp "++" (EVar "capable") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EVar "absent") (EVar "name"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "given"))))) (EApp (EVar "externDeclNamesOfDecls") (EVar "runtimeDecls"))))))))
(DTypeSig false "endsWithKeyword" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsWithKeyword" ((PVar "line") (PVar "kw")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EMethodRef "map") (EVar "toChars")) (EApp (EApp (EVar "stripSuffix") (EVar "kw")) (EApp (EVar "trimAscii") (EVar "line"))))) (DoExpr (EMatch (EVar "before") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "cs")) () (EMatch (EApp (EVar "last") (EVar "cs")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_"))))))))))))
(DTypeSig false "filterEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "filterEmpty" ((PVar "lines")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EBinOp "/=" (EApp (EVar "trimAscii") (EVar "x")) (ELit (LString ""))))) (EVar "lines")))
(DTypeSig false "endsWithBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsWithBlankLine" ((PVar "src")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "stringLength") (EVar "src"))) (DoExpr (EIf (EBinOp ">=" (EVar "len") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "len") (ELit (LInt 2)))) (EVar "len")) (EVar "src")) (ELit (LString "\n\n"))) (EVar "False")))))
(DTypeSig true "needsMore" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "needsMore" ((PVar "source")) (EIf (EApp (EVar "endsWithBlankLine") (EVar "source")) (EVar "False") (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "splitString") (ELit (LString "\n"))) (EVar "source"))) (DoLet false false (PVar "nonEmpty") (EApp (EVar "filterEmpty") (EVar "lines"))) (DoExpr (EMatch (EApp (EVar "L.last") (EVar "nonEmpty")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "last")) () (EBlock (DoLet false false (PVar "first") (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "last")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "last")) (ELit (LString "")))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LString " "))) (EBinOp "==" (EVar "first") (ELit (LString "\t")))) (EApp (EApp (EVar "endsWithKeyword") (EVar "last")) (ELit (LString "where"))))))))))))
(DTypeSig false "declTypeAnnotations" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declTypeAnnotations" ((PList)) (EListLit))
(DFunDef false "declTypeAnnotations" ((PCons (PRec "DData" ((rf "dataName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (ETuple (ELit (LString "type")) (EVar "n")) (EApp (EVar "declTypeAnnotations") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons (PRec "DInterface" ((rf "name" (PVar "n"))) true) (PVar "rest"))) (EBinOp "::" (ETuple (ELit (LString "interface")) (EVar "n")) (EApp (EVar "declTypeAnnotations") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "declTypeAnnotations") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons PWild (PVar "rest"))) (EApp (EVar "declTypeAnnotations") (EVar "rest")))
(DTypeSig false "startsWithAt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithAt" ((PVar "s")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "@")))))
(DTypeSig false "userSchemes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "userSchemes" ((PList) PWild) (EListLit))
(DFunDef false "userSchemes" ((PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest")) (PVar "known")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "known")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known")) (EIf (EApp (EVar "startsWithAt") (EVar "n")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "n") (EVar "s")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "sessionModuleId" (TyCon "String"))
(DFunDef false "sessionModuleId" () (ELit (LString "$repl")))
(DTypeSig false "sessionWalk" (TyFun (TyCon "EntryTrust") (TyFun (TyCon "Imported") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolveWalk"))))))
(DFunDef false "sessionWalk" ((PVar "trust") (PVar "imported") (PVar "runtimeDecls") (PVar "preludeDecls")) (ERecordUpdate (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "preludeDecls")) ((fa "rwAllowInternal" (EVar "False")) (fa "rwTrusted" (EIf (EFieldAccess (EVar "trust") "etTrusted") (EBinOp "::" (EVar "sessionModuleId") (EFieldAccess (EVar "imported") "trusted")) (EFieldAccess (EVar "imported") "trusted"))) (fa "rwClasses" (EFieldAccess (EVar "imported") "classes")))))
(DData Public "Imported" () ((variant "Imported" (ConNamed (field "imports" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "trusted" (TyApp (TyCon "List") (TyCon "String"))) (field "classes" (TyCon "TrustClasses")) (field "owned" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "nothingImported" (TyFun (TyCon "EntryTrust") (TyCon "Imported")))
(DFunDef false "nothingImported" ((PVar "trust")) (ERecordCreate "Imported" ((fa "imports" (EListLit)) (fa "modules" (EListLit)) (fa "trusted" (EListLit)) (fa "classes" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass"))) (fa "owned" (EListLit)))))
(DTypeSig true "importedModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "importedModules" ((PVar "roots") (PVar "parsed") (PVar "source")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (ELam (PWild (PVar "text")) (EApp (EVar "parseLocatedResult") (EVar "text")))) (EVar "parsed")) (ELam ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "Some") (EVar "source")) (EVar "None")))) (EVar "stdinEntry")) (EVar "roots"))) (DoExpr (EMatch (EFieldAccess (EVar "load") "jlResult") (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "codedLoadErrorMessage") (EVar "fault")))) (arm (PCon "Ok" (PTuple (PVar "modules") PWild)) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "m") "path") (EVar "stdinEntry")) (EBinOp "/=" (EFieldAccess (EVar "m") "modId") (ELit (LString "core")))))) (EVar "modules")) (EFieldAccess (EVar "load") "jlSources") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "decls"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "path") (EVar "stdinEntry")))) (EVar "modules"))))))))))
(DTypeSig true "importRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importRoots" ((PVar "stdlibDir")) (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "stdinEntry")) (EListLit (EVar "stdlibDir"))))
(DTypeSig false "sessionImports" (TyFun (TyCon "Session") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Imported"))))))
(DFunDef false "sessionImports" ((PVar "session") (PVar "inputs")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "decls"))) (EApp (EVar "hasUseDecls") (EVar "decls")))) (EVar "inputs")) (arm (PList) () (EApp (EVar "Ok") (EApp (EVar "nothingImported") (EFieldAccess (EVar "session") "seTrust")))) (arm (PVar "importing") () (ELet false (PVar "roots") (EApp (EVar "importRoots") (EFieldAccess (EVar "session") "seStdlibDir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "importedModules") (EVar "roots")) (EFieldAccess (EVar "session") "seParsed")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "importing"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "loaded") PWild (PVar "entry")) () (ELet false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "loaded")) (ELet false (PTuple (PVar "trusted") (PVar "classes")) (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "stdinEntry")) (EVar "roots")) (EFieldAccess (EVar "session") "seStdlibDir")) (EVar "pairs")) (ELet false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "stdinEntry")) (EVar "roots")) (EFieldAccess (EVar "session") "seStdlibDir")) (EVar "pairs")) (EApp (EVar "Ok") (ERecordCreate "Imported" ((fa "imports" (EApp (EApp (EMethodRef "filter") (EVar "isImport")) (EVar "entry"))) (fa "modules" (EApp (EVar "desugaredModPairs") (EVar "loaded"))) (fa "trusted" (EVar "trusted")) (fa "classes" (EVar "classes")) (fa "owned" (EVar "owned"))))))))))))))))
(DTypeSig false "replEntry" (TyCon "String"))
(DFunDef false "replEntry" () (ELit (LString "./repl")))
(DTypeSig true "judgeReplProject" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EntryTrust")))))
(DFunDef false "judgeReplProject" ((PVar "stdlibDir")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "replEntry")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "replEntry"))) (arm (PCon "Some" (PVar "le")) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorText") (ELam (PWild PWild) (EListLit))) (EApp (EVar "Some") (EVar "stdlibDir"))) (ELit (LString ""))) (EVar "replEntry")) (EVar "le")))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the package graph judged the manifest above"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "replEntry")))) (DoLet false false (PVar "trust") (EApp (EApp (EVar "entryTrust") (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (ELit (LString "repl")))) (EVar "stdlibDir"))) (DoExpr (EApp (EVar "Ok") (EMatch (EFieldAccess (EVar "trust") "etClass") (arm (PCon "TrustNoProject") () (ERecordUpdate (EVar "trust") ((fa "etClass" (EVar "TrustWorkingDirectory"))))) (arm PWild () (EVar "trust")))))))))
(DTypeAlias false "PipelineResult" () (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))
(DTypeSig false "runPipeline" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "PipelineResult")))))
(DFunDef false "runPipeline" ((PVar "src") (PVar "newDecls")) (EBlock (DoLet false false (PVar "session") (EUnOp "!" (EVar "sessionRef"))) (DoLet false false (PVar "inputs") (EBinOp "++" (EUnOp "!" (EVar "accumulatedRef")) (EListLit (ETuple (EVar "src") (EVar "newDecls"))))) (DoExpr (EMatch (EApp (EApp (EVar "sessionImports") (EVar "session")) (EVar "inputs")) (arm (PCon "Err" (PVar "msg")) () (ETuple (EListLit (EVar "msg")) (EListLit) (EListLit))) (arm (PCon "Ok" (PVar "imported")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "d"))))) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "inputs")))) (DoExpr (EApp (EApp (EApp (EVar "runSession") (EVar "session")) (EVar "imported")) (EApp (EVar "desugar") (EBinOp "++" (EFieldAccess (EVar "imported") "imports") (EVar "written")))))))))))
(DTypeSig false "runSession" (TyFun (TyCon "Session") (TyFun (TyCon "Imported") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "PipelineResult"))))))
(DFunDef false "runSession" ((PVar "session") (PVar "imported") (PVar "combined")) (EBlock (DoLet false false (PVar "preludeDecls") (EFieldAccess (EVar "session") "sePrelude")) (DoLet false false (PVar "resolved") (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EApp (EApp (EVar "sessionWalk") (EFieldAccess (EVar "session") "seTrust")) (EVar "imported")) (EFieldAccess (EVar "session") "seRuntime")) (EVar "preludeDecls"))) (EBinOp "++" (EFieldAccess (EVar "imported") "modules") (EListLit (ETuple (EVar "sessionModuleId") (EVar "combined")))))) (DoLet false false (PVar "resErrs") (EApp (EApp (EVar "hintResErrors") (EApp (EVar "stdlibExportsReader") (EApp (EVar "importRoots") (EFieldAccess (EVar "session") "seStdlibDir")))) (EApp (EVar "resolvedErrors") (EVar "resolved")))) (DoExpr (EMatch (EVar "resErrs") (arm (PCons PWild PWild) () (ETuple (EApp (EApp (EMethodRef "map") (EVar "resDiagText")) (EVar "resErrs")) (EListLit) (EListLit))) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "elab") PWild (PVar "allSchemes")) (EApp (EApp (EApp (EVar "elaborateModulesWithSchemes") (EApp (EApp (EVar "withHeldPrelude") (EVar "preludeDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EFieldAccess (EVar "imported") "owned")))) (EVar "False")) (EVar "resolved"))) (DoLet false false (PVar "tcErrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "d"))))) (EFieldAccess (EVar "elab") "erPerModule"))) (DoExpr (EMatch (EVar "tcErrs") (arm (PCons PWild PWild) () (ETuple (EApp (EApp (EMethodRef "map") (EVar "tcDiagText")) (EVar "tcErrs")) (EListLit) (EListLit))) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "coreM") (PVar "modulesM")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EFieldAccess (EVar "elab") "erCore") (EFieldAccess (EVar "elab") "erModules")))) (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EApp (EVar "evalModulesRootEnvFacts") (EApp (EVar "factsOfElab") (EVar "elab"))) (EFieldAccess (EVar "session") "seExterns")) (EVar "coreM")) (EVar "modulesM"))) (DoExpr (ETuple (EListLit) (EVar "allSchemes") (EVar "bindings")))))))))))))
(DTypeSig false "printErr" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printErr" ((PVar "msg")) (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "<repl>: ")) (EVar "msg"))))
(DTypeSig true "printParseErr" (TyFun (TyCon "Int") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printParseErr" ((PVar "prefix") (PVar "e")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "parseErrorLine") (EVar "e"))) (DoLet false false (PVar "col") (EApp (EVar "parseErrorCol") (EVar "e"))) (DoLet false false (PVar "adjusted") (EIf (EBinOp "==" (EVar "line") (ELit (LInt 1))) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "col") (EVar "prefix"))) (EVar "col"))) (DoLet false false (PVar "said") (EApp (EApp (EVar "codedParseError") (EVar "e")) (EApp (EVar "parseErrorMessage") (EVar "e")))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<repl>:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "adjusted")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))))))
(DTypeSig false "mayFailAtInit" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "mayFailAtInit" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "mayFailAtInit") (EVar "d")))
(DFunDef false "mayFailAtInit" ((PCon "DFunDef" PWild PWild (PList) PWild PWild PWild)) (EVar "True"))
(DFunDef false "mayFailAtInit" ((PCon "DLetGroup" PWild PWild)) (EVar "True"))
(DFunDef false "mayFailAtInit" (PWild) (EVar "False"))
(DTypeSig false "scratchRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "scratchRoot" (PWild) (EApp (EApp (EVar "optionOr") (ELit (LString "/var/tmp/medaka-scratch"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SCRATCH")))))
(DTypeSig false "definesMain" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "definesMain" ((PVar "decls")) (EApp (EApp (EVar "contains") (ELit (LString "main"))) (EApp (EApp (EVar "declaredNames") (EVar "NsValue")) (EVar "decls"))))
(DTypeSig false "probeSession" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "probeSession" ((PVar "inputs")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "text") (PVar "decls"))) (EIf (EApp (EVar "definesMain") (EVar "decls")) (EApp (EApp (EVar "repeat") (EApp (EApp (EVar "countOccurrences") (ELit (LString "\n"))) (EVar "text"))) (ELit (LString "\n"))) (EVar "text")))) (EVar "inputs"))))
(DTypeSig false "initFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "initFailure" ((PVar "medaka") (PVar "src")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "scratchRoot") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "creating the scratch root; a missing root fails the mktemp below, which is handled"))) (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "root"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka_repl_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out"))) (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/session.mdk")))) (DoLet false false (PVar "session") (EApp (EVar "probeSession") (EUnOp "!" (EVar "accumulatedRef")))) (DoLet false false (PVar "failure") (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "session"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "src"))) (ELit (LString "main = ()\n")))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EListLit (ELit (LString "run")) (ELit (LString "--engine=eval")) (EVar "file"))) (arm (PCon "Ok" (PTuple (PVar "rc") PWild (PVar "err"))) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rc") (ELit (LInt 0))) (EApp (EApp (EVar "hasSubstring") (ELit (LString "runtime error"))) (EVar "err"))) (EApp (EVar "Some") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (ELit (LString ""))) (EVar "err")))) (EVar "None"))) (arm (PCon "Err" PWild) () (EVar "None")))) (arm (PCon "Err" PWild) () (EVar "None")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the probe's temp dir; a leftover dir is harmless"))) (EApp (EApp (EVar "runCommand") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir"))))) (DoExpr (EVar "failure")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "processDeclParsed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "processDeclParsed" ((PVar "src") (PVar "newDecls")) (EMatch (EIf (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "mayFailAtInit")) (EVar "newDecls")) (EApp (EVar "not") (EApp (EVar "definesMain") (EVar "newDecls")))) (EApp (EApp (EVar "initFailure") (EApp (EVar "executablePath") (ELit LUnit))) (EVar "src")) (EVar "None")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "printErr") (EVar "msg"))) (arm (PCon "None") () (EApp (EApp (EVar "acceptDecls") (EVar "src")) (EVar "newDecls")))))
(DTypeSig false "acceptDecls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "acceptDecls" ((PVar "src") (PVar "newDecls")) (EBlock (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") (PVar "_bindings")) (EApp (EApp (EVar "runPipeline") (EVar "src")) (EVar "newDecls"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EDictApp "each") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EBlock (DoLet false false (PVar "known") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EUnOp "!" (EVar "userBindingsRef")))) (DoLet false false (PVar "newSchemes") (EApp (EApp (EVar "userSchemes") (EVar "allSchemes")) (EVar "known"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "printNewScheme")) (EVar "newSchemes"))) (DoLet false false (PVar "typeAnns") (EApp (EVar "declTypeAnnotations") (EVar "newDecls"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "printTypeAnn")) (EVar "typeAnns"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "accumulatedRef")) (EBinOp "++" (EUnOp "!" (EVar "accumulatedRef")) (EListLit (ETuple (EVar "src") (EVar "newDecls")))))) (DoLet false false (PVar "newUserBindings") (EApp (EApp (EMethodRef "map") (EVar "schemeToBinding")) (EVar "newSchemes"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "userBindingsRef")) (EBinOp "++" (EUnOp "!" (EVar "userBindingsRef")) (EVar "newUserBindings"))))))))))
(DTypeSig false "printNewScheme" (TyFun (TyTuple (TyCon "String") (TyCon "PubScheme")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printNewScheme" ((PTuple (PVar "n") (PVar "s"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EVar "s")))) (ELit (LString "")))))
(DTypeSig false "printTypeAnn" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printTypeAnn" ((PTuple (PVar "kind") (PVar "name"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "schemeToBinding" (TyFun (TyTuple (TyCon "String") (TyCon "PubScheme")) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "schemeToBinding" ((PTuple (PVar "n") (PVar "s"))) (ETuple (EVar "n") (EApp (EVar "ppPubScheme") (EVar "s"))))
(DTypeSig false "replWrapPrefix" (TyCon "String"))
(DFunDef false "replWrapPrefix" () (ELit (LString "expr () = ")))
(DTypeSig false "replBinderName" (TyCon "String"))
(DFunDef false "replBinderName" () (ELit (LString "$replExpr")))
(DTypeSig false "parseExpression" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "parseExpression" ((PVar "src")) (ELetGroup ((lgb "bound" (clause ((PCons (PCon "DFunDef" (PVar "pub") PWild (PVar "ps") (PVar "body") (PVar "loc") (PVar "bid")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "replBinderName")) (EVar "ps")) (EVar "body")) (EVar "loc")) (EVar "bid")) (EVar "rest"))) (clause ((PVar "ds")) (EVar "ds")))) (EApp (EApp (EMethodRef "map") (EVar "bound")) (EApp (EVar "parseResult") (EBinOp "++" (EVar "replWrapPrefix") (EVar "src"))))))
(DTypeSig false "replWrapLen" (TyCon "Int"))
(DFunDef false "replWrapLen" () (EApp (EVar "stringLength") (EVar "replWrapPrefix")))
(DTypeSig true "replResultScheme" (TyFun (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "PubScheme"))))
(DFunDef false "replResultScheme" ((PVar "published")) (EMatch (EFieldAccess (EVar "published") "psScheme") (arm (PCon "Forall" (PVar "qs") (PVar "es") (PVar "auths") (PVar "residual") PWild (PVar "t")) () (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "res")) () (EApp (EVar "Some") (EApp (EApp (EVar "PubScheme") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "qs")) (EVar "es")) (EVar "auths")) (EVar "residual")) (EVar "row")) (EVar "res"))) (EFieldAccess (EVar "published") "psContext")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "processExprParsed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processExprParsed" ((PVar "newDecls")) (EBlock (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") (PVar "bindings")) (EApp (EApp (EVar "runPipeline") (ELit (LString ""))) (EVar "newDecls"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EDictApp "each") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EBlock (DoLet false false (PVar "valOpt") (EApp (EApp (EVar "lookupBinding") (EVar "replBinderName")) (EVar "bindings"))) (DoLet false false (PVar "schemeOpt") (EApp (EApp (EVar "lookupAssoc") (EVar "replBinderName")) (EVar "allSchemes"))) (DoExpr (EMatch (ETuple (EVar "valOpt") (EVar "schemeOpt")) (arm (PTuple (PCon "Some" (PVar "v")) (PCon "Some" (PVar "scheme"))) () (EMatch (EApp (EVar "replResultScheme") (EVar "scheme")) (arm (PCon "Some" (PVar "rs")) () (EBlock (DoLet false false (PVar "vStr") (EApp (EApp (EVar "renderValue") (EMethodRef "display")) (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "vStr"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EVar "rs")))) (ELit (LString ""))))))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit))))))))))
(DTypeSig false "processTypeCmd" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "processTypeCmd" ((PVar "commandLen") (PVar "exprSrc")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "exprSrc"))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (EApp (EVar "ePutStrLn") (ELit (LString ":type requires an expression"))) (EMatch (EApp (EVar "parseExpression") (EVar "exprSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "printParseErr") (EBinOp "-" (EVar "replWrapLen") (EVar "commandLen"))) (EVar "e"))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EVar "processTypeParsed") (EVar "raw"))))))))
(DTypeSig false "processTypeParsed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processTypeParsed" ((PVar "newDecls")) (EBlock (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") PWild) (EApp (EApp (EVar "runPipeline") (ELit (LString ""))) (EVar "newDecls"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EDictApp "each") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "replBinderName")) (EVar "allSchemes")) (arm (PCon "Some" (PVar "scheme")) () (EMatch (EApp (EVar "replResultScheme") (EVar "scheme")) (arm (PCon "Some" (PVar "rs")) () (EApp (EVar "putStrLn") (EApp (EVar "ppPubScheme") (EVar "rs")))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit))))))))
(DTypeSig false "processBrowse" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processBrowse" (PWild) (EBlock (DoLet false false (PVar "bindings") (EUnOp "!" (EVar "userBindingsRef"))) (DoExpr (EIf (EApp (EVar "listNull") (EVar "bindings")) (EApp (EVar "putStrLn") (ELit (LString "(no user-defined bindings)"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "sortByKey") (EVar "bindings"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "printBrowseLine")) (EVar "sorted"))))))))
(DTypeSig false "printBrowseLine" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printBrowseLine" ((PTuple (PVar "n") (PVar "t"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "")))))
(DTypeSig false "listNull" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "listNull" ((PList)) (EVar "True"))
(DFunDef false "listNull" (PWild) (EVar "False"))
(DTypeSig false "sortByKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "sortByKey" ((PList)) (EListLit))
(DFunDef false "sortByKey" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "insertSorted") (EVar "x")) (EApp (EVar "sortByKey") (EVar "rest"))))
(DTypeSig false "insertSorted" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "insertSorted" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertSorted" ((PTuple (PVar "k") (PVar "v")) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "rest"))) (EIf (EBinOp "<=" (EVar "k") (EVar "k2")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EApp (EApp (EVar "insertSorted") (ETuple (EVar "k") (EVar "v"))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "processReset" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processReset" (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "accumulatedRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "userBindingsRef")) (EListLit))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "Session reset"))))))
(DTypeSig false "processCommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "processCommand" ((PVar "cmd")) (EIf (EBinOp "||" (EBinOp "==" (EVar "cmd") (ELit (LString ":quit"))) (EBinOp "==" (EVar "cmd") (ELit (LString ":q")))) (EVar "False") (EIf (EBinOp "==" (EVar "cmd") (ELit (LString ":reset"))) (EBlock (DoExpr (EApp (EVar "processReset") (ELit LUnit))) (DoExpr (EVar "True"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "cmd") (ELit (LString ":browse"))) (EBinOp "==" (EVar "cmd") (ELit (LString ":env")))) (EBlock (DoExpr (EApp (EVar "processBrowse") (ELit LUnit))) (DoExpr (EVar "True"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":type"))) (EVar "cmd")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (EApp (EVar "stringLength") (EVar "cmd"))) (EVar "cmd"))) (DoExpr (EApp (EApp (EVar "processTypeCmd") (ELit (LInt 5))) (EVar "rest"))) (DoExpr (EVar "True"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":t "))) (EVar "cmd")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EApp (EVar "stringLength") (EVar "cmd"))) (EVar "cmd"))) (DoExpr (EApp (EApp (EVar "processTypeCmd") (ELit (LInt 3))) (EVar "rest"))) (DoExpr (EVar "True"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Unknown command: ")) (EVar "cmd")) (ELit (LString " (try :browse, :type, :reset, :quit)"))))) (DoExpr (EVar "True")))))))))
(DTypeSig true "replLoop" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "replLoop" (PWild) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka repl (:quit to exit, :reset to clear session)")))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))
(DTypeSig false "replLoopGo" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "replLoopGo" ((PVar "buf") (PVar "cont")) (EBlock (DoExpr (EApp (EVar "putStr") (EIf (EVar "cont") (ELit (LString "  ")) (ELit (LString "> "))))) (DoExpr (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PVar "newBuf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "buf"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "\n")))) (DoExpr (EIf (EApp (EVar "not") (EVar "cont")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "trimmed")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "trimmed")) (ELit (LString ":")))) (EBlock (DoLet false false (PVar "keepGoing") (EApp (EVar "processCommand") (EVar "trimmed"))) (DoExpr (EIf (EVar "keepGoing") (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")) (ELit LUnit)))) (EIf (EApp (EVar "needsMore") (EVar "newBuf")) (EApp (EApp (EVar "replLoopGo") (EVar "newBuf")) (EVar "True")) (EBlock (DoExpr (EApp (EVar "dispatchInput") (EVar "newBuf"))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))))) (EIf (EApp (EVar "needsMore") (EVar "newBuf")) (EApp (EApp (EVar "replLoopGo") (EVar "newBuf")) (EVar "True")) (EBlock (DoExpr (EApp (EVar "dispatchInput") (EVar "newBuf"))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))))))))))
(DTypeSig false "dispatchInput" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dispatchInput" ((PVar "src")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (ELit LUnit) (EBlock (DoLet false false (PVar "expression") (EApp (EVar "parseExpression") (EVar "src"))) (DoExpr (EMatch (EVar "expression") (arm (PCon "Ok" (PList (PVar "expr"))) () (EApp (EVar "processExprParsed") (EListLit (EVar "expr")))) (arm PWild () (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Ok" (PList)) () (ELit LUnit)) (arm (PCon "Ok" (PVar "decls")) () (EApp (EApp (EVar "processDeclParsed") (EVar "src")) (EVar "decls"))) (arm (PCon "Err" (PVar "declError")) () (EMatch (EVar "expression") (arm (PCon "Err" (PVar "exprError")) () (EApp (EApp (EVar "printInputError") (EVar "declError")) (EVar "exprError"))) (arm PWild () (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "declError"))))))))))))))
(DTypeSig false "printInputError" (TyFun (TyCon "ParseError") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printInputError" ((PVar "declError") (PVar "exprError")) (EBlock (DoLet false false (PVar "declLine") (EApp (EVar "parseErrorLine") (EVar "declError"))) (DoLet false false (PVar "exprLine") (EApp (EVar "parseErrorLine") (EVar "exprError"))) (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "exprLine") (ELit (LInt 1))) (EVar "replWrapLen") (ELit (LInt 0)))) (DoLet false false (PVar "exprCol") (EBinOp "-" (EApp (EVar "parseErrorCol") (EVar "exprError")) (EVar "prefix"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">" (EVar "declLine") (EVar "exprLine")) (EBinOp "&&" (EBinOp "==" (EVar "declLine") (EVar "exprLine")) (EBinOp ">" (EApp (EVar "parseErrorCol") (EVar "declError")) (EVar "exprCol")))) (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "declError")) (EApp (EApp (EVar "printParseErr") (EVar "replWrapLen")) (EVar "exprError"))))))
