# META
source_lines=572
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
--   1. Tokenize input to classify (decl vs expr) BEFORE calling parse.
--   2. Expression input wrapped as `__repl__ () = <src>` so parse succeeds; the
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

import frontend.ast.{Decl(..), DataVis(..), IfaceMethod(..)}
import frontend.lexer.{Token(..), tokenize}
import frontend.parser.{
  parseResult, ParseError, parseErrorLine, parseErrorCol, parseErrorMessage
}
import frontend.desugar.{desugar}
import frontend.resolve.{resolveProgram, ppResError}
import types.repr.{Mono(..), ppScheme, Scheme(..), normalize}
import types.typecheck.{
  driveInputsFor, elaborateModulesWithSchemes, pubSchemes, tcMsg
}
import driver.build_cmd.{withHeldPrelude}
import types.target_profile.{selectedProfile}
import types.private_mangle.{mangleCtorCollisionsPair}
import types.program_facts.{factsOfElab}
import eval.eval.{
  Value(..),
  evalOneRootEnvFacts,
  testCapableExterns,
  funNamesOf,
  ppValue,
  lookupBinding,
  force,
  applyValue,
}
import support.util.{contains, startsWith}
import string.{
  split as splitString, trimAscii, replaceAll, contains as hasSubstring
}

-- ── Session state ─────────────────────────────────────────────────────────
accumulatedRef : Ref (List Decl)
accumulatedRef = Ref []

knownNamesRef : Ref (List String)
knownNamesRef = Ref []

userBindingsRef : Ref (List (String, String))
userBindingsRef = Ref []

-- The source text of every accepted declaration input, in order.
sessionSrcRef : Ref String
sessionSrcRef = Ref ""

runtimeDeclsRef : Ref (List Decl)
runtimeDeclsRef = Ref []

preludeDeclsRef : Ref (List Decl)
preludeDeclsRef = Ref []

preludeNamesRef : Ref (List String)
preludeNamesRef = Ref []

-- ── Initialise session ────────────────────────────────────────────────────
-- The names a whole-graph check of the prelude would list: top-level binders
-- plus interface method names (the check lists methods as schemes too).
preludeBinderNames : List Decl -> List String
preludeBinderNames decls = funNamesOf decls ++ flatMap ifaceMethodNames decls

ifaceMethodNames : Decl -> List String
ifaceMethodNames (DAttrib _ d) = ifaceMethodNames d
ifaceMethodNames (DInterface { methods, ... }) =
  map
    (m => match m
      IfaceMethod n _ _ _ => n)
    methods
ifaceMethodNames _ = []

export
initSession : List Decl -> List Decl -> Unit
initSession runtimeDecls preludeDecls =
  runtimeDeclsRef := runtimeDecls
  preludeDeclsRef := preludeDecls
  let prelNames = preludeBinderNames preludeDecls
  preludeNamesRef := prelNames
  knownNamesRef := prelNames
  accumulatedRef := []
  userBindingsRef := []
  sessionSrcRef := ""

-- ── Input classification ──────────────────────────────────────────────────
isDeclStartToken : Token -> Bool
isDeclStartToken TData = True
isDeclStartToken TInterface = True
isDeclStartToken TImpl = True
isDeclStartToken TImport = True
isDeclStartToken TExtern = True
isDeclStartToken TType = True
isDeclStartToken TNewtype = True
isDeclStartToken TProp = True
isDeclStartToken TTest = True
isDeclStartToken TEffect = True
isDeclStartToken TPublic = True
isDeclStartToken TExport = True
isDeclStartToken _ = False

skipNoiseToks : List Token -> List Token
skipNoiseToks [] = []
skipNoiseToks (TNewline :: rest) = skipNoiseToks rest
skipNoiseToks (TIndent :: rest) = skipNoiseToks rest
skipNoiseToks (TDedent :: rest) = skipNoiseToks rest
skipNoiseToks ts = ts

-- Heuristic: does the token stream look like a declaration?
looksLikeDecl : List Token -> Bool
looksLikeDecl toks = match skipNoiseToks toks
  [] => False
  first :: rest =>
    if isDeclStartToken first then
      True
    else match first
      TIdent _ => afterIdentToks (skipNoiseToks rest)
      TUpper _ => afterIdentToks (skipNoiseToks rest)
      _ => False

-- After an identifier on the LHS: skip more LHS tokens, look for `=` not `==`.
afterIdentToks : List Token -> Bool
afterIdentToks [] = False
afterIdentToks (TEqual :: _) = True
afterIdentToks (TEqEq :: _) = False
afterIdentToks ((TIdent _) :: rest) = afterIdentToks (skipNoiseToks rest)
afterIdentToks ((TUpper _) :: rest) = afterIdentToks (skipNoiseToks rest)
afterIdentToks (TLParen :: rest) = afterParenToks (skipNoiseToks rest)
afterIdentToks (TUnderscore :: rest) = afterIdentToks (skipNoiseToks rest)
afterIdentToks _ = False

afterParenToks : List Token -> Bool
afterParenToks [] = False
afterParenToks (TRParen :: rest) = afterIdentToks (skipNoiseToks rest)
afterParenToks (_ :: rest) = afterParenToks rest

export
isDecl : String -> Bool
isDecl src = looksLikeDecl (tokenize src)

-- ── Multi-line continuation heuristic ────────────────────────────────────
isIdentChar : String -> Bool
isIdentChar s =
  let c = if stringLength s > 0 then stringSlice 0 1 s else ""
  c >= "a" && c <= "z"
    || c >= "A" && c <= "Z"
    || c >= "0" && c <= "9"
    || c == "_"

endsWithKeyword : String -> String -> Bool
endsWithKeyword line kw =
  let s = trimAscii line
  let ls = stringLength s
  let lk = stringLength kw
  if ls < lk then
    False
  else
    let suffix = stringSlice (ls - lk) ls s
    if suffix == kw then
      if ls == lk then
        True
      else
        not (isIdentChar (stringSlice (ls - lk - 1) (ls - lk) s))
    else
      False

filterEmpty : List String -> List String
filterEmpty [] = []
filterEmpty (x :: rest)
  | trimAscii x == "" = filterEmpty rest
  | otherwise = x :: filterEmpty rest

lastLine : List String -> Option String
lastLine [] = None
lastLine [x] = Some x
lastLine (_ :: rest) = lastLine rest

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
    match lastLine nonEmpty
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
declTypeAnnotations (_ :: rest) = declTypeAnnotations rest

startsWithAt : String -> Bool
startsWithAt s = stringLength s > 0 && stringSlice 0 1 s == "@"

-- Filter scheme list to only new user-visible names.
userSchemes : List (String, Scheme) -> List String -> List (String, Scheme)
userSchemes [] _ = []
userSchemes ((n, s) :: rest) known
  | contains n known = userSchemes rest known
  | startsWithAt n = userSchemes rest known
  | otherwise = (n, s) :: userSchemes rest known

lookupScheme : String -> List (String, Scheme) -> Option Scheme
lookupScheme _ [] = None
lookupScheme name ((n, s) :: rest)
  | name == n = Some s
  | otherwise = lookupScheme name rest

runPipeline : List Decl ->
  <IO> (List String, List (String, Scheme), List (String, Value <IO>))
runPipeline combined =
  let runtimeDecls = !runtimeDeclsRef
  let preludeDecls = !preludeDeclsRef
  let resErrs = resolveProgram runtimeDecls preludeDecls combined
  match resErrs
    e :: _ => (map ppResError resErrs, [], [])
    [] =>
      -- One drive yields the diagnostics, the entry's own schemes and the
      -- elaborated trees.  The prelude stays whole: a session definition
      -- shadows a core name only for session code, never inside core.
      let (elab, _, allSchemes) = elaborateModulesWithSchemes (withHeldPrelude
        preludeDecls
        (driveInputsFor
          !selectedProfile
          False
          [])) False runtimeDecls preludeDecls [
        ("__repl__", combined),
      ]
      let coreE = elab.erCore
      let modulesE = elab.erModules
      let diagsE = elab.erPerModule
      let tcErrs = flatMap (d => fst (snd d)) diagsE
      match tcErrs
        e :: _ => (map tcMsg tcErrs, [], [])
        [] =>
          let (coreM, modulesM) = mangleCtorCollisionsPair [] (coreE, modulesE)
          let facts = factsOfElab elab
          let bindings = evalOneRootEnvFacts facts (testCapableExterns
            ()) coreM (
            "__repl__",
            flatMap snd modulesM,
          )
          ([], pubSchemes allSchemes, bindings)
-- DRIVER-COLLAPSE Phase 3/4: eval via the 1-module wrapper (evalOneRootEnvFacts
-- = evalModulesRootEnvFacts over [("__repl__", combined)]) instead of the flat
-- evalProgram (preludeDecls ++ combined).  The prelude is installed
-- GLOBALLY and the session decls as the root module's LOCALS; the returned
-- frame is local ∪ imports ∪ globals — the same by-name surface evalProgram
-- exposed (so the `__repl__` lookup + `:browse`/`:env` are unchanged).

combinedDecls : List Decl -> List Decl
combinedDecls newDecls = !accumulatedRef ++ newDecls

-- ── Output helpers ────────────────────────────────────────────────────────
printErr : String -> <IO> Unit
printErr msg = ePutStrLn ("<repl>: " ++ msg)

printParseErr : Int -> ParseError -> <IO> Unit
printParseErr prefix e =
  let line = parseErrorLine e
  let col = parseErrorCol e
  let adjusted = if line == 1 then max 0 (col - prefix) else col
  ePutStrLn
    "<repl>:\{intToString line}:\{intToString adjusted}: \{parseErrorMessage e}"

mapIO : (a -> <IO> Unit) -> List a -> <IO> Unit
mapIO _ [] = ()
mapIO f (x :: rest) =
  let _ = f x
  mapIO f rest

mapIO_ : (a -> <IO> Unit) -> List a -> <IO> Unit
mapIO_ _ [] = ()
mapIO_ f (x :: rest) =
  let _ = f x
  mapIO_ f rest

-- ── Process a declaration input ───────────────────────────────────────────
processDeclInput : String -> <IO> Unit
processDeclInput src = match parseResult src
  Err e => printParseErr 0 e
  Ok raw => processDeclParsed src (desugar raw)

-- A top-level value binding is initialised when the program starts, and an
-- initialiser that aborts ends the process: Medaka panics are not catchable.
mayFailAtInit : Decl -> Bool
mayFailAtInit (DAttrib _ d) = mayFailAtInit d
mayFailAtInit (DFunDef _ _ [] _ _ _) = True
mayFailAtInit (DLetGroup _ _) = True
mayFailAtInit _ = False

scratchRoot : Unit -> <IO> String
scratchRoot _ = optionOr "/var/tmp/medaka-scratch" (getEnv "MEDAKA_SCRATCH")

-- The runtime error the session plus [src] raises at startup, found by running
-- the combined source in a child [medaka] `run`; None when it starts cleanly or
-- the child cannot be set up.  The message names the line within the session
-- source, which is the only place a location survives the child's abort.
export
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
      let hasMain = contains "main" !knownNamesRef
      let mainDef = if hasMain then "" else "main = ()\n"
      let failure = match writeFile file (!sessionSrcRef ++ src ++ mainDef)
        Ok _ => match runCommand medaka ["run", file]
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
  match (if any mayFailAtInit newDecls then
    initFailure (executablePath ()) src
  else
    None)
    Some msg => printErr msg
    None => acceptDecls src newDecls

-- The pipeline evaluates the session, so it runs only after [initFailure]
-- found the new declarations start cleanly.
acceptDecls : String -> List Decl -> <IO> Unit
acceptDecls src newDecls =
  let combined = combinedDecls newDecls
  let (errs, allSchemes, _bindings) = runPipeline combined
  match errs
    e :: _ => mapIO_ printErr errs
    [] =>
      let known = !knownNamesRef
      let newSchemes = userSchemes allSchemes known
      mapIO printNewScheme newSchemes
      let typeAnns = declTypeAnnotations newDecls
      mapIO_ printTypeAnn typeAnns
      let newNames = map fst newSchemes ++ map snd typeAnns
      accumulatedRef := !accumulatedRef ++ newDecls
      knownNamesRef := known ++ newNames
      let newUserBindings = map schemeToBinding newSchemes
      userBindingsRef := !userBindingsRef ++ newUserBindings
      sessionSrcRef := !sessionSrcRef ++ src

printNewScheme : (String, Scheme) -> <IO> Unit
printNewScheme (n, s) = putStrLn "val \{n} : \{ppScheme s}"

printTypeAnn : (String, String) -> <IO> Unit
printTypeAnn (kind, name) = putStrLn "\{kind} \{name}"

schemeToBinding : (String, Scheme) -> (String, String)
schemeToBinding (n, s) = (n, ppScheme s)

-- ── Process an expression input ───────────────────────────────────────────
-- An expression is bound as the unit function `__repl__`, the source text after the
-- `__repl__ () = ` prefix of [replWrapLen] characters.
replWrapPrefix : String
replWrapPrefix = "__repl__ () = "

replWrap : String -> String
replWrap src = replWrapPrefix ++ src

replWrapLen : Int
replWrapLen = stringLength replWrapPrefix

-- The scheme of the expression's value, read off the unit function's scheme: the result
-- type, with the function arrow's row as the value's forcing row.
export
replResultScheme : Scheme -> Option Scheme
replResultScheme (Forall qs es auths residual _ t) = match normalize t
  TFun _ row res => Some (Forall qs es auths residual row res)
  _ => None

processExprInput : String -> <IO> Unit
processExprInput src = match parseResult (replWrap src)
  Err e => printParseErr replWrapLen e
  Ok raw => processExprParsed (desugar raw)

processExprParsed : List Decl -> <IO> Unit
processExprParsed newDecls =
  let combined = combinedDecls newDecls
  let (errs, allSchemes, bindings) = runPipeline combined
  match errs
    e :: _ => mapIO_ printErr errs
    [] =>
      let valOpt = lookupBinding "__repl__" bindings
      let schemeOpt = lookupScheme "__repl__" allSchemes
      match (valOpt, schemeOpt)
        (Some v, Some scheme) => match replResultScheme scheme
          Some rs =>
            let vStr = ppValue (force (applyValue (force v) VUnit))
            putStrLn "\{vStr} : \{ppScheme rs}"
          None => ()
        _ => ()

-- ── Process :type command ─────────────────────────────────────────────────
processTypeCmd : Int -> String -> <IO> Unit
processTypeCmd commandLen exprSrc =
  let trimmed = trimAscii exprSrc
  if trimmed == "" then
    ePutStrLn ":type requires an expression"
  else match parseResult (replWrap exprSrc)
    Err e => printParseErr (replWrapLen - commandLen) e
    Ok raw => processTypeParsed (desugar raw)

processTypeParsed : List Decl -> <IO> Unit
processTypeParsed newDecls =
  let combined = combinedDecls newDecls
  let (errs, allSchemes, _) = runPipeline combined
  match errs
    e :: _ => mapIO_ printErr errs
    [] => match lookupScheme "__repl__" allSchemes
      Some scheme => match replResultScheme scheme
        Some rs => putStrLn (ppScheme rs)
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
    mapIO_ printBrowseLine sorted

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
  sessionSrcRef := ""
  knownNamesRef := !preludeNamesRef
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
  else if isDecl src then
    processDeclInput src
  else
    processExprInput src

-- ── String utilities ──────────────────────────────────────────────────────
-- Trimming is `string.trimAscii` (imported above).
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "DataVis" true) (mem "IfaceMethod" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenize" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false) (mem "ParseError" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolveProgram" false) (mem "ppResError" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "ppScheme" false) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "elaborateModulesWithSchemes" false) (mem "pubSchemes" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "withHeldPrelude" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisionsPair" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "evalOneRootEnvFacts" false) (mem "testCapableExterns" false) (mem "funNamesOf" false) (mem "ppValue" false) (mem "lookupBinding" false) (mem "force" false) (mem "applyValue" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "split" false "splitString") (mem "trimAscii" false) (mem "replaceAll" false) (mem "contains" false "hasSubstring"))))
(DTypeSig false "accumulatedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "accumulatedRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "knownNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "knownNamesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "userBindingsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "userBindingsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "sessionSrcRef" (TyApp (TyCon "Ref") (TyCon "String")))
(DFunDef false "sessionSrcRef" () (EApp (EVar "Ref") (ELit (LString ""))))
(DTypeSig false "runtimeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "runtimeDeclsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "preludeDeclsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludeNamesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeBinderNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludeBinderNames" ((PVar "decls")) (EBinOp "++" (EApp (EVar "funNamesOf") (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodNames")) (EVar "decls"))))
(DTypeSig false "ifaceMethodNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodNames") (EVar "d")))
(DFunDef false "ifaceMethodNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) () (EVar "n"))))) (EVar "methods")))
(DFunDef false "ifaceMethodNames" (PWild) (EListLit))
(DTypeSig true "initSession" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "initSession" ((PVar "runtimeDecls") (PVar "preludeDecls")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "runtimeDeclsRef")) (EVar "runtimeDecls"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EVar "preludeDecls"))) (DoLet false false (PVar "prelNames") (EApp (EVar "preludeBinderNames") (EVar "preludeDecls"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeNamesRef")) (EVar "prelNames"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "knownNamesRef")) (EVar "prelNames"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "accumulatedRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "userBindingsRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "sessionSrcRef")) (ELit (LString ""))))))
(DTypeSig false "isDeclStartToken" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isDeclStartToken" ((PCon "TData")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TInterface")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TImpl")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TImport")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TExtern")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TType")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TNewtype")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TProp")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TTest")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TEffect")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TPublic")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TExport")) (EVar "True"))
(DFunDef false "isDeclStartToken" (PWild) (EVar "False"))
(DTypeSig false "skipNoiseToks" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "skipNoiseToks" ((PList)) (EListLit))
(DFunDef false "skipNoiseToks" ((PCons (PCon "TNewline") (PVar "rest"))) (EApp (EVar "skipNoiseToks") (EVar "rest")))
(DFunDef false "skipNoiseToks" ((PCons (PCon "TIndent") (PVar "rest"))) (EApp (EVar "skipNoiseToks") (EVar "rest")))
(DFunDef false "skipNoiseToks" ((PCons (PCon "TDedent") (PVar "rest"))) (EApp (EVar "skipNoiseToks") (EVar "rest")))
(DFunDef false "skipNoiseToks" ((PVar "ts")) (EVar "ts"))
(DTypeSig false "looksLikeDecl" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool")))
(DFunDef false "looksLikeDecl" ((PVar "toks")) (EMatch (EApp (EVar "skipNoiseToks") (EVar "toks")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "first") (PVar "rest")) () (EIf (EApp (EVar "isDeclStartToken") (EVar "first")) (EVar "True") (EMatch (EVar "first") (arm (PCon "TIdent" PWild) () (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest")))) (arm (PCon "TUpper" PWild) () (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest")))) (arm PWild () (EVar "False")))))))
(DTypeSig false "afterIdentToks" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool")))
(DFunDef false "afterIdentToks" ((PList)) (EVar "False"))
(DFunDef false "afterIdentToks" ((PCons (PCon "TEqual") PWild)) (EVar "True"))
(DFunDef false "afterIdentToks" ((PCons (PCon "TEqEq") PWild)) (EVar "False"))
(DFunDef false "afterIdentToks" ((PCons (PCon "TIdent" PWild) (PVar "rest"))) (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterIdentToks" ((PCons (PCon "TUpper" PWild) (PVar "rest"))) (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterIdentToks" ((PCons (PCon "TLParen") (PVar "rest"))) (EApp (EVar "afterParenToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterIdentToks" ((PCons (PCon "TUnderscore") (PVar "rest"))) (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterIdentToks" (PWild) (EVar "False"))
(DTypeSig false "afterParenToks" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool")))
(DFunDef false "afterParenToks" ((PList)) (EVar "False"))
(DFunDef false "afterParenToks" ((PCons (PCon "TRParen") (PVar "rest"))) (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterParenToks" ((PCons PWild (PVar "rest"))) (EApp (EVar "afterParenToks") (EVar "rest")))
(DTypeSig true "isDecl" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDecl" ((PVar "src")) (EApp (EVar "looksLikeDecl") (EApp (EVar "tokenize") (EVar "src"))))
(DTypeSig false "isIdentChar" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIdentChar" ((PVar "s")) (EBlock (DoLet false false (PVar "c") (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "")))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "a"))) (EBinOp "<=" (EVar "c") (ELit (LString "z")))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "A"))) (EBinOp "<=" (EVar "c") (ELit (LString "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "0"))) (EBinOp "<=" (EVar "c") (ELit (LString "9"))))) (EBinOp "==" (EVar "c") (ELit (LString "_")))))))
(DTypeSig false "endsWithKeyword" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsWithKeyword" ((PVar "line") (PVar "kw")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "trimAscii") (EVar "line"))) (DoLet false false (PVar "ls") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "lk") (EApp (EVar "stringLength") (EVar "kw"))) (DoExpr (EIf (EBinOp "<" (EVar "ls") (EVar "lk")) (EVar "False") (EBlock (DoLet false false (PVar "suffix") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "ls") (EVar "lk"))) (EVar "ls")) (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "suffix") (EVar "kw")) (EIf (EBinOp "==" (EVar "ls") (EVar "lk")) (EVar "True") (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EBinOp "-" (EVar "ls") (EVar "lk")) (ELit (LInt 1)))) (EBinOp "-" (EVar "ls") (EVar "lk"))) (EVar "s"))))) (EVar "False"))))))))
(DTypeSig false "filterEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "filterEmpty" ((PList)) (EListLit))
(DFunDef false "filterEmpty" ((PCons (PVar "x") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "x")) (ELit (LString ""))) (EApp (EVar "filterEmpty") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EVar "filterEmpty") (EVar "rest"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "lastLine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastLine" ((PList)) (EVar "None"))
(DFunDef false "lastLine" ((PList (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "lastLine" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastLine") (EVar "rest")))
(DTypeSig false "endsWithBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsWithBlankLine" ((PVar "src")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "stringLength") (EVar "src"))) (DoExpr (EIf (EBinOp ">=" (EVar "len") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "len") (ELit (LInt 2)))) (EVar "len")) (EVar "src")) (ELit (LString "\n\n"))) (EVar "False")))))
(DTypeSig true "needsMore" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "needsMore" ((PVar "source")) (EIf (EApp (EVar "endsWithBlankLine") (EVar "source")) (EVar "False") (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "splitString") (ELit (LString "\n"))) (EVar "source"))) (DoLet false false (PVar "nonEmpty") (EApp (EVar "filterEmpty") (EVar "lines"))) (DoExpr (EMatch (EApp (EVar "lastLine") (EVar "nonEmpty")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "last")) () (EBlock (DoLet false false (PVar "first") (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "last")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "last")) (ELit (LString "")))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LString " "))) (EBinOp "==" (EVar "first") (ELit (LString "\t")))) (EApp (EApp (EVar "endsWithKeyword") (EVar "last")) (ELit (LString "where"))))))))))))
(DTypeSig false "declTypeAnnotations" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declTypeAnnotations" ((PList)) (EListLit))
(DFunDef false "declTypeAnnotations" ((PCons (PRec "DData" ((rf "dataName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (ETuple (ELit (LString "type")) (EVar "n")) (EApp (EVar "declTypeAnnotations") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons (PRec "DInterface" ((rf "name" (PVar "n"))) true) (PVar "rest"))) (EBinOp "::" (ETuple (ELit (LString "interface")) (EVar "n")) (EApp (EVar "declTypeAnnotations") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons PWild (PVar "rest"))) (EApp (EVar "declTypeAnnotations") (EVar "rest")))
(DTypeSig false "startsWithAt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithAt" ((PVar "s")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "@")))))
(DTypeSig false "userSchemes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "userSchemes" ((PList) PWild) (EListLit))
(DFunDef false "userSchemes" ((PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest")) (PVar "known")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "known")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known")) (EIf (EApp (EVar "startsWithAt") (EVar "n")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "n") (EVar "s")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "lookupScheme" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "Option") (TyCon "Scheme")))))
(DFunDef false "lookupScheme" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupScheme" ((PVar "name") (PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (EVar "n")) (EApp (EVar "Some") (EVar "s")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupScheme") (EVar "name")) (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "runPipeline" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))))
(DFunDef false "runPipeline" ((PVar "combined")) (EBlock (DoLet false false (PVar "runtimeDecls") (EUnOp "!" (EVar "runtimeDeclsRef"))) (DoLet false false (PVar "preludeDecls") (EUnOp "!" (EVar "preludeDeclsRef"))) (DoLet false false (PVar "resErrs") (EApp (EApp (EApp (EVar "resolveProgram") (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "combined"))) (DoExpr (EMatch (EVar "resErrs") (arm (PCons (PVar "e") PWild) () (ETuple (EApp (EApp (EVar "map") (EVar "ppResError")) (EVar "resErrs")) (EListLit) (EListLit))) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "elab") PWild (PVar "allSchemes")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithSchemes") (EApp (EApp (EVar "withHeldPrelude") (EVar "preludeDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)))) (EVar "False")) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EListLit (ETuple (ELit (LString "__repl__")) (EVar "combined"))))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "diagsE") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "tcErrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "d"))))) (EVar "diagsE"))) (DoExpr (EMatch (EVar "tcErrs") (arm (PCons (PVar "e") PWild) () (ETuple (EApp (EApp (EVar "map") (EVar "tcMsg")) (EVar "tcErrs")) (EListLit) (EListLit))) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "coreM") (PVar "modulesM")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EVar "coreE") (EVar "modulesE")))) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreM")) (ETuple (ELit (LString "__repl__")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesM"))))) (DoExpr (ETuple (EListLit) (EApp (EVar "pubSchemes") (EVar "allSchemes")) (EVar "bindings")))))))))))))
(DTypeSig false "combinedDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "combinedDecls" ((PVar "newDecls")) (EBinOp "++" (EUnOp "!" (EVar "accumulatedRef")) (EVar "newDecls")))
(DTypeSig false "printErr" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printErr" ((PVar "msg")) (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "<repl>: ")) (EVar "msg"))))
(DTypeSig false "printParseErr" (TyFun (TyCon "Int") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printParseErr" ((PVar "prefix") (PVar "e")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "parseErrorLine") (EVar "e"))) (DoLet false false (PVar "col") (EApp (EVar "parseErrorCol") (EVar "e"))) (DoLet false false (PVar "adjusted") (EIf (EBinOp "==" (EVar "line") (ELit (LInt 1))) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "col") (EVar "prefix"))) (EVar "col"))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<repl>:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "adjusted")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString "")))))))
(DTypeSig false "mapIO" (TyFun (TyFun (TyVar "a") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "mapIO" (PWild (PList)) (ELit LUnit))
(DFunDef false "mapIO" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false PWild (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "mapIO") (EVar "f")) (EVar "rest")))))
(DTypeSig false "mapIO_" (TyFun (TyFun (TyVar "a") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "mapIO_" (PWild (PList)) (ELit LUnit))
(DFunDef false "mapIO_" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false PWild (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "mapIO_") (EVar "f")) (EVar "rest")))))
(DTypeSig false "processDeclInput" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processDeclInput" ((PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "e"))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EApp (EVar "processDeclParsed") (EVar "src")) (EApp (EVar "desugar") (EVar "raw"))))))
(DTypeSig false "mayFailAtInit" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "mayFailAtInit" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "mayFailAtInit") (EVar "d")))
(DFunDef false "mayFailAtInit" ((PCon "DFunDef" PWild PWild (PList) PWild PWild PWild)) (EVar "True"))
(DFunDef false "mayFailAtInit" ((PCon "DLetGroup" PWild PWild)) (EVar "True"))
(DFunDef false "mayFailAtInit" (PWild) (EVar "False"))
(DTypeSig false "scratchRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "scratchRoot" (PWild) (EApp (EApp (EVar "optionOr") (ELit (LString "/var/tmp/medaka-scratch"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SCRATCH")))))
(DTypeSig true "initFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "initFailure" ((PVar "medaka") (PVar "src")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "scratchRoot") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "creating the scratch root; a missing root fails the mktemp below, which is handled"))) (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "root"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka_repl_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out"))) (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/session.mdk")))) (DoLet false false (PVar "hasMain") (EApp (EApp (EVar "contains") (ELit (LString "main"))) (EUnOp "!" (EVar "knownNamesRef")))) (DoLet false false (PVar "mainDef") (EIf (EVar "hasMain") (ELit (LString "")) (ELit (LString "main = ()\n")))) (DoLet false false (PVar "failure") (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EBinOp "++" (EBinOp "++" (EUnOp "!" (EVar "sessionSrcRef")) (EVar "src")) (EVar "mainDef"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EListLit (ELit (LString "run")) (EVar "file"))) (arm (PCon "Ok" (PTuple (PVar "rc") PWild (PVar "err"))) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rc") (ELit (LInt 0))) (EApp (EApp (EVar "hasSubstring") (ELit (LString "runtime error"))) (EVar "err"))) (EApp (EVar "Some") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (ELit (LString ""))) (EVar "err")))) (EVar "None"))) (arm (PCon "Err" PWild) () (EVar "None")))) (arm (PCon "Err" PWild) () (EVar "None")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the probe's temp dir; a leftover dir is harmless"))) (EApp (EApp (EVar "runCommand") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir"))))) (DoExpr (EVar "failure")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "processDeclParsed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "processDeclParsed" ((PVar "src") (PVar "newDecls")) (EMatch (EIf (EApp (EApp (EVar "any") (EVar "mayFailAtInit")) (EVar "newDecls")) (EApp (EApp (EVar "initFailure") (EApp (EVar "executablePath") (ELit LUnit))) (EVar "src")) (EVar "None")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "printErr") (EVar "msg"))) (arm (PCon "None") () (EApp (EApp (EVar "acceptDecls") (EVar "src")) (EVar "newDecls")))))
(DTypeSig false "acceptDecls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "acceptDecls" ((PVar "src") (PVar "newDecls")) (EBlock (DoLet false false (PVar "combined") (EApp (EVar "combinedDecls") (EVar "newDecls"))) (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") (PVar "_bindings")) (EApp (EVar "runPipeline") (EVar "combined"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "mapIO_") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EBlock (DoLet false false (PVar "known") (EUnOp "!" (EVar "knownNamesRef"))) (DoLet false false (PVar "newSchemes") (EApp (EApp (EVar "userSchemes") (EVar "allSchemes")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "mapIO") (EVar "printNewScheme")) (EVar "newSchemes"))) (DoLet false false (PVar "typeAnns") (EApp (EVar "declTypeAnnotations") (EVar "newDecls"))) (DoExpr (EApp (EApp (EVar "mapIO_") (EVar "printTypeAnn")) (EVar "typeAnns"))) (DoLet false false (PVar "newNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "newSchemes")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "typeAnns")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "accumulatedRef")) (EBinOp "++" (EUnOp "!" (EVar "accumulatedRef")) (EVar "newDecls")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "knownNamesRef")) (EBinOp "++" (EVar "known") (EVar "newNames")))) (DoLet false false (PVar "newUserBindings") (EApp (EApp (EVar "map") (EVar "schemeToBinding")) (EVar "newSchemes"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "userBindingsRef")) (EBinOp "++" (EUnOp "!" (EVar "userBindingsRef")) (EVar "newUserBindings")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "sessionSrcRef")) (EBinOp "++" (EUnOp "!" (EVar "sessionSrcRef")) (EVar "src"))))))))))
(DTypeSig false "printNewScheme" (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printNewScheme" ((PTuple (PVar "n") (PVar "s"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppScheme") (EVar "s")))) (ELit (LString "")))))
(DTypeSig false "printTypeAnn" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printTypeAnn" ((PTuple (PVar "kind") (PVar "name"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "schemeToBinding" (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "schemeToBinding" ((PTuple (PVar "n") (PVar "s"))) (ETuple (EVar "n") (EApp (EVar "ppScheme") (EVar "s"))))
(DTypeSig false "replWrapPrefix" (TyCon "String"))
(DFunDef false "replWrapPrefix" () (ELit (LString "__repl__ () = ")))
(DTypeSig false "replWrap" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "replWrap" ((PVar "src")) (EBinOp "++" (EVar "replWrapPrefix") (EVar "src")))
(DTypeSig false "replWrapLen" (TyCon "Int"))
(DFunDef false "replWrapLen" () (EApp (EVar "stringLength") (EVar "replWrapPrefix")))
(DTypeSig true "replResultScheme" (TyFun (TyCon "Scheme") (TyApp (TyCon "Option") (TyCon "Scheme"))))
(DFunDef false "replResultScheme" ((PCon "Forall" (PVar "qs") (PVar "es") (PVar "auths") (PVar "residual") PWild (PVar "t"))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "res")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "qs")) (EVar "es")) (EVar "auths")) (EVar "residual")) (EVar "row")) (EVar "res")))) (arm PWild () (EVar "None"))))
(DTypeSig false "processExprInput" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processExprInput" ((PVar "src")) (EMatch (EApp (EVar "parseResult") (EApp (EVar "replWrap") (EVar "src"))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "printParseErr") (EVar "replWrapLen")) (EVar "e"))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EVar "processExprParsed") (EApp (EVar "desugar") (EVar "raw"))))))
(DTypeSig false "processExprParsed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processExprParsed" ((PVar "newDecls")) (EBlock (DoLet false false (PVar "combined") (EApp (EVar "combinedDecls") (EVar "newDecls"))) (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") (PVar "bindings")) (EApp (EVar "runPipeline") (EVar "combined"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "mapIO_") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EBlock (DoLet false false (PVar "valOpt") (EApp (EApp (EVar "lookupBinding") (ELit (LString "__repl__"))) (EVar "bindings"))) (DoLet false false (PVar "schemeOpt") (EApp (EApp (EVar "lookupScheme") (ELit (LString "__repl__"))) (EVar "allSchemes"))) (DoExpr (EMatch (ETuple (EVar "valOpt") (EVar "schemeOpt")) (arm (PTuple (PCon "Some" (PVar "v")) (PCon "Some" (PVar "scheme"))) () (EMatch (EApp (EVar "replResultScheme") (EVar "scheme")) (arm (PCon "Some" (PVar "rs")) () (EBlock (DoLet false false (PVar "vStr") (EApp (EVar "ppValue") (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "vStr"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppScheme") (EVar "rs")))) (ELit (LString ""))))))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit))))))))))
(DTypeSig false "processTypeCmd" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "processTypeCmd" ((PVar "commandLen") (PVar "exprSrc")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "exprSrc"))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (EApp (EVar "ePutStrLn") (ELit (LString ":type requires an expression"))) (EMatch (EApp (EVar "parseResult") (EApp (EVar "replWrap") (EVar "exprSrc"))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "printParseErr") (EBinOp "-" (EVar "replWrapLen") (EVar "commandLen"))) (EVar "e"))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EVar "processTypeParsed") (EApp (EVar "desugar") (EVar "raw")))))))))
(DTypeSig false "processTypeParsed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processTypeParsed" ((PVar "newDecls")) (EBlock (DoLet false false (PVar "combined") (EApp (EVar "combinedDecls") (EVar "newDecls"))) (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") PWild) (EApp (EVar "runPipeline") (EVar "combined"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "mapIO_") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EMatch (EApp (EApp (EVar "lookupScheme") (ELit (LString "__repl__"))) (EVar "allSchemes")) (arm (PCon "Some" (PVar "scheme")) () (EMatch (EApp (EVar "replResultScheme") (EVar "scheme")) (arm (PCon "Some" (PVar "rs")) () (EApp (EVar "putStrLn") (EApp (EVar "ppScheme") (EVar "rs")))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit))))))))
(DTypeSig false "processBrowse" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processBrowse" (PWild) (EBlock (DoLet false false (PVar "bindings") (EUnOp "!" (EVar "userBindingsRef"))) (DoExpr (EIf (EApp (EVar "listNull") (EVar "bindings")) (EApp (EVar "putStrLn") (ELit (LString "(no user-defined bindings)"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "sortByKey") (EVar "bindings"))) (DoExpr (EApp (EApp (EVar "mapIO_") (EVar "printBrowseLine")) (EVar "sorted"))))))))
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
(DFunDef false "insertSorted" ((PTuple (PVar "k") (PVar "v")) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "rest"))) (EIf (EBinOp "<=" (EVar "k") (EVar "k2")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EApp (EApp (EVar "insertSorted") (ETuple (EVar "k") (EVar "v"))) (EVar "rest"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "processReset" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processReset" (PWild) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "accumulatedRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "userBindingsRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "sessionSrcRef")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "knownNamesRef")) (EUnOp "!" (EVar "preludeNamesRef")))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "Session reset"))))))
(DTypeSig false "processCommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "processCommand" ((PVar "cmd")) (EIf (EBinOp "||" (EBinOp "==" (EVar "cmd") (ELit (LString ":quit"))) (EBinOp "==" (EVar "cmd") (ELit (LString ":q")))) (EVar "False") (EIf (EBinOp "==" (EVar "cmd") (ELit (LString ":reset"))) (EBlock (DoExpr (EApp (EVar "processReset") (ELit LUnit))) (DoExpr (EVar "True"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "cmd") (ELit (LString ":browse"))) (EBinOp "==" (EVar "cmd") (ELit (LString ":env")))) (EBlock (DoExpr (EApp (EVar "processBrowse") (ELit LUnit))) (DoExpr (EVar "True"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":type"))) (EVar "cmd")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (EApp (EVar "stringLength") (EVar "cmd"))) (EVar "cmd"))) (DoExpr (EApp (EApp (EVar "processTypeCmd") (ELit (LInt 5))) (EVar "rest"))) (DoExpr (EVar "True"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":t "))) (EVar "cmd")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EApp (EVar "stringLength") (EVar "cmd"))) (EVar "cmd"))) (DoExpr (EApp (EApp (EVar "processTypeCmd") (ELit (LInt 3))) (EVar "rest"))) (DoExpr (EVar "True"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Unknown command: ")) (EVar "cmd")) (ELit (LString " (try :browse, :type, :reset, :quit)"))))) (DoExpr (EVar "True")))))))))
(DTypeSig true "replLoop" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "replLoop" (PWild) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka repl (:quit to exit, :reset to clear session)")))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))
(DTypeSig false "replLoopGo" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "replLoopGo" ((PVar "buf") (PVar "cont")) (EBlock (DoExpr (EApp (EVar "putStr") (EIf (EVar "cont") (ELit (LString "  ")) (ELit (LString "> "))))) (DoExpr (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PVar "newBuf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "buf"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "\n")))) (DoExpr (EIf (EApp (EVar "not") (EVar "cont")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "trimmed")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "trimmed")) (ELit (LString ":")))) (EBlock (DoLet false false (PVar "keepGoing") (EApp (EVar "processCommand") (EVar "trimmed"))) (DoExpr (EIf (EVar "keepGoing") (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")) (ELit LUnit)))) (EIf (EApp (EVar "needsMore") (EVar "newBuf")) (EApp (EApp (EVar "replLoopGo") (EVar "newBuf")) (EVar "True")) (EBlock (DoExpr (EApp (EVar "dispatchInput") (EVar "newBuf"))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))))) (EIf (EApp (EVar "needsMore") (EVar "newBuf")) (EApp (EApp (EVar "replLoopGo") (EVar "newBuf")) (EVar "True")) (EBlock (DoExpr (EApp (EVar "dispatchInput") (EVar "newBuf"))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))))))))))
(DTypeSig false "dispatchInput" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dispatchInput" ((PVar "src")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (ELit LUnit) (EIf (EApp (EVar "isDecl") (EVar "src")) (EApp (EVar "processDeclInput") (EVar "src")) (EApp (EVar "processExprInput") (EVar "src")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "DataVis" true) (mem "IfaceMethod" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenize" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false) (mem "ParseError" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolveProgram" false) (mem "ppResError" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "ppScheme" false) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "elaborateModulesWithSchemes" false) (mem "pubSchemes" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "withHeldPrelude" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleCtorCollisionsPair" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "evalOneRootEnvFacts" false) (mem "testCapableExterns" false) (mem "funNamesOf" false) (mem "ppValue" false) (mem "lookupBinding" false) (mem "force" false) (mem "applyValue" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "split" false "splitString") (mem "trimAscii" false) (mem "replaceAll" false) (mem "contains" false "hasSubstring"))))
(DTypeSig false "accumulatedRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "accumulatedRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "knownNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "knownNamesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "userBindingsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "userBindingsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "sessionSrcRef" (TyApp (TyCon "Ref") (TyCon "String")))
(DFunDef false "sessionSrcRef" () (EApp (EVar "Ref") (ELit (LString ""))))
(DTypeSig false "runtimeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "runtimeDeclsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeDeclsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "preludeDeclsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeNamesRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludeNamesRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "preludeBinderNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "preludeBinderNames" ((PVar "decls")) (EBinOp "++" (EApp (EVar "funNamesOf") (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodNames")) (EVar "decls"))))
(DTypeSig false "ifaceMethodNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodNames") (EVar "d")))
(DFunDef false "ifaceMethodNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) () (EVar "n"))))) (EVar "methods")))
(DFunDef false "ifaceMethodNames" (PWild) (EListLit))
(DTypeSig true "initSession" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "initSession" ((PVar "runtimeDecls") (PVar "preludeDecls")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "runtimeDeclsRef")) (EVar "runtimeDecls"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeDeclsRef")) (EVar "preludeDecls"))) (DoLet false false (PVar "prelNames") (EApp (EVar "preludeBinderNames") (EVar "preludeDecls"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "preludeNamesRef")) (EVar "prelNames"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "knownNamesRef")) (EVar "prelNames"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "accumulatedRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "userBindingsRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "sessionSrcRef")) (ELit (LString ""))))))
(DTypeSig false "isDeclStartToken" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isDeclStartToken" ((PCon "TData")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TInterface")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TImpl")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TImport")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TExtern")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TType")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TNewtype")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TProp")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TTest")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TEffect")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TPublic")) (EVar "True"))
(DFunDef false "isDeclStartToken" ((PCon "TExport")) (EVar "True"))
(DFunDef false "isDeclStartToken" (PWild) (EVar "False"))
(DTypeSig false "skipNoiseToks" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "skipNoiseToks" ((PList)) (EListLit))
(DFunDef false "skipNoiseToks" ((PCons (PCon "TNewline") (PVar "rest"))) (EApp (EVar "skipNoiseToks") (EVar "rest")))
(DFunDef false "skipNoiseToks" ((PCons (PCon "TIndent") (PVar "rest"))) (EApp (EVar "skipNoiseToks") (EVar "rest")))
(DFunDef false "skipNoiseToks" ((PCons (PCon "TDedent") (PVar "rest"))) (EApp (EVar "skipNoiseToks") (EVar "rest")))
(DFunDef false "skipNoiseToks" ((PVar "ts")) (EVar "ts"))
(DTypeSig false "looksLikeDecl" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool")))
(DFunDef false "looksLikeDecl" ((PVar "toks")) (EMatch (EApp (EVar "skipNoiseToks") (EVar "toks")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "first") (PVar "rest")) () (EIf (EApp (EVar "isDeclStartToken") (EVar "first")) (EVar "True") (EMatch (EVar "first") (arm (PCon "TIdent" PWild) () (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest")))) (arm (PCon "TUpper" PWild) () (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest")))) (arm PWild () (EVar "False")))))))
(DTypeSig false "afterIdentToks" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool")))
(DFunDef false "afterIdentToks" ((PList)) (EVar "False"))
(DFunDef false "afterIdentToks" ((PCons (PCon "TEqual") PWild)) (EVar "True"))
(DFunDef false "afterIdentToks" ((PCons (PCon "TEqEq") PWild)) (EVar "False"))
(DFunDef false "afterIdentToks" ((PCons (PCon "TIdent" PWild) (PVar "rest"))) (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterIdentToks" ((PCons (PCon "TUpper" PWild) (PVar "rest"))) (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterIdentToks" ((PCons (PCon "TLParen") (PVar "rest"))) (EApp (EVar "afterParenToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterIdentToks" ((PCons (PCon "TUnderscore") (PVar "rest"))) (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterIdentToks" (PWild) (EVar "False"))
(DTypeSig false "afterParenToks" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool")))
(DFunDef false "afterParenToks" ((PList)) (EVar "False"))
(DFunDef false "afterParenToks" ((PCons (PCon "TRParen") (PVar "rest"))) (EApp (EVar "afterIdentToks") (EApp (EVar "skipNoiseToks") (EVar "rest"))))
(DFunDef false "afterParenToks" ((PCons PWild (PVar "rest"))) (EApp (EVar "afterParenToks") (EVar "rest")))
(DTypeSig true "isDecl" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDecl" ((PVar "src")) (EApp (EVar "looksLikeDecl") (EApp (EVar "tokenize") (EVar "src"))))
(DTypeSig false "isIdentChar" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIdentChar" ((PVar "s")) (EBlock (DoLet false false (PVar "c") (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "")))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "a"))) (EBinOp "<=" (EVar "c") (ELit (LString "z")))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "A"))) (EBinOp "<=" (EVar "c") (ELit (LString "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LString "0"))) (EBinOp "<=" (EVar "c") (ELit (LString "9"))))) (EBinOp "==" (EVar "c") (ELit (LString "_")))))))
(DTypeSig false "endsWithKeyword" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsWithKeyword" ((PVar "line") (PVar "kw")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "trimAscii") (EVar "line"))) (DoLet false false (PVar "ls") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "lk") (EApp (EVar "stringLength") (EVar "kw"))) (DoExpr (EIf (EBinOp "<" (EVar "ls") (EVar "lk")) (EVar "False") (EBlock (DoLet false false (PVar "suffix") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "ls") (EVar "lk"))) (EVar "ls")) (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "suffix") (EVar "kw")) (EIf (EBinOp "==" (EVar "ls") (EVar "lk")) (EVar "True") (EApp (EVar "not") (EApp (EVar "isIdentChar") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EBinOp "-" (EVar "ls") (EVar "lk")) (ELit (LInt 1)))) (EBinOp "-" (EVar "ls") (EVar "lk"))) (EVar "s"))))) (EVar "False"))))))))
(DTypeSig false "filterEmpty" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "filterEmpty" ((PList)) (EListLit))
(DFunDef false "filterEmpty" ((PCons (PVar "x") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "x")) (ELit (LString ""))) (EApp (EVar "filterEmpty") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EVar "filterEmpty") (EVar "rest"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "lastLine" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastLine" ((PList)) (EVar "None"))
(DFunDef false "lastLine" ((PList (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "lastLine" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastLine") (EVar "rest")))
(DTypeSig false "endsWithBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsWithBlankLine" ((PVar "src")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "stringLength") (EVar "src"))) (DoExpr (EIf (EBinOp ">=" (EVar "len") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "len") (ELit (LInt 2)))) (EVar "len")) (EVar "src")) (ELit (LString "\n\n"))) (EVar "False")))))
(DTypeSig true "needsMore" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "needsMore" ((PVar "source")) (EIf (EApp (EVar "endsWithBlankLine") (EVar "source")) (EVar "False") (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "splitString") (ELit (LString "\n"))) (EVar "source"))) (DoLet false false (PVar "nonEmpty") (EApp (EVar "filterEmpty") (EVar "lines"))) (DoExpr (EMatch (EApp (EVar "lastLine") (EVar "nonEmpty")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "last")) () (EBlock (DoLet false false (PVar "first") (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "last")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "last")) (ELit (LString "")))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LString " "))) (EBinOp "==" (EVar "first") (ELit (LString "\t")))) (EApp (EApp (EVar "endsWithKeyword") (EVar "last")) (ELit (LString "where"))))))))))))
(DTypeSig false "declTypeAnnotations" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declTypeAnnotations" ((PList)) (EListLit))
(DFunDef false "declTypeAnnotations" ((PCons (PRec "DData" ((rf "dataName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (ETuple (ELit (LString "type")) (EVar "n")) (EApp (EVar "declTypeAnnotations") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons (PRec "DInterface" ((rf "name" (PVar "n"))) true) (PVar "rest"))) (EBinOp "::" (ETuple (ELit (LString "interface")) (EVar "n")) (EApp (EVar "declTypeAnnotations") (EVar "rest"))))
(DFunDef false "declTypeAnnotations" ((PCons PWild (PVar "rest"))) (EApp (EVar "declTypeAnnotations") (EVar "rest")))
(DTypeSig false "startsWithAt" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithAt" ((PVar "s")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "@")))))
(DTypeSig false "userSchemes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "userSchemes" ((PList) PWild) (EListLit))
(DFunDef false "userSchemes" ((PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest")) (PVar "known")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "known")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known")) (EIf (EApp (EVar "startsWithAt") (EVar "n")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "n") (EVar "s")) (EApp (EApp (EVar "userSchemes") (EVar "rest")) (EVar "known"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))
(DTypeSig false "lookupScheme" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "Option") (TyCon "Scheme")))))
(DFunDef false "lookupScheme" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupScheme" ((PVar "name") (PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (EVar "n")) (EApp (EVar "Some") (EVar "s")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookupScheme") (EVar "name")) (EVar "rest")) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "runPipeline" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyRow ("IO") None))))))))
(DFunDef false "runPipeline" ((PVar "combined")) (EBlock (DoLet false false (PVar "runtimeDecls") (EUnOp "!" (EVar "runtimeDeclsRef"))) (DoLet false false (PVar "preludeDecls") (EUnOp "!" (EVar "preludeDeclsRef"))) (DoLet false false (PVar "resErrs") (EApp (EApp (EApp (EVar "resolveProgram") (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "combined"))) (DoExpr (EMatch (EVar "resErrs") (arm (PCons (PVar "e") PWild) () (ETuple (EApp (EApp (EMethodRef "map") (EVar "ppResError")) (EVar "resErrs")) (EListLit) (EListLit))) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "elab") PWild (PVar "allSchemes")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithSchemes") (EApp (EApp (EVar "withHeldPrelude") (EVar "preludeDecls")) (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit)))) (EVar "False")) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EListLit (ETuple (ELit (LString "__repl__")) (EVar "combined"))))) (DoLet false false (PVar "coreE") (EFieldAccess (EVar "elab") "erCore")) (DoLet false false (PVar "modulesE") (EFieldAccess (EVar "elab") "erModules")) (DoLet false false (PVar "diagsE") (EFieldAccess (EVar "elab") "erPerModule")) (DoLet false false (PVar "tcErrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "d"))))) (EVar "diagsE"))) (DoExpr (EMatch (EVar "tcErrs") (arm (PCons (PVar "e") PWild) () (ETuple (EApp (EApp (EMethodRef "map") (EVar "tcMsg")) (EVar "tcErrs")) (EListLit) (EListLit))) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "coreM") (PVar "modulesM")) (EApp (EApp (EVar "mangleCtorCollisionsPair") (EListLit)) (ETuple (EVar "coreE") (EVar "modulesE")))) (DoLet false false (PVar "facts") (EApp (EVar "factsOfElab") (EVar "elab"))) (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EApp (EVar "evalOneRootEnvFacts") (EVar "facts")) (EApp (EVar "testCapableExterns") (ELit LUnit))) (EVar "coreM")) (ETuple (ELit (LString "__repl__")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesM"))))) (DoExpr (ETuple (EListLit) (EApp (EVar "pubSchemes") (EVar "allSchemes")) (EVar "bindings")))))))))))))
(DTypeSig false "combinedDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "combinedDecls" ((PVar "newDecls")) (EBinOp "++" (EUnOp "!" (EVar "accumulatedRef")) (EVar "newDecls")))
(DTypeSig false "printErr" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printErr" ((PVar "msg")) (EApp (EVar "ePutStrLn") (EBinOp "++" (ELit (LString "<repl>: ")) (EVar "msg"))))
(DTypeSig false "printParseErr" (TyFun (TyCon "Int") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printParseErr" ((PVar "prefix") (PVar "e")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "parseErrorLine") (EVar "e"))) (DoLet false false (PVar "col") (EApp (EVar "parseErrorCol") (EVar "e"))) (DoLet false false (PVar "adjusted") (EIf (EBinOp "==" (EVar "line") (ELit (LInt 1))) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "col") (EVar "prefix"))) (EVar "col"))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<repl>:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "adjusted")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString "")))))))
(DTypeSig false "mapIO" (TyFun (TyFun (TyVar "a") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "mapIO" (PWild (PList)) (ELit LUnit))
(DFunDef false "mapIO" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false PWild (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "mapIO") (EVar "f")) (EVar "rest")))))
(DTypeSig false "mapIO_" (TyFun (TyFun (TyVar "a") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "mapIO_" (PWild (PList)) (ELit LUnit))
(DFunDef false "mapIO_" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false PWild (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "mapIO_") (EVar "f")) (EVar "rest")))))
(DTypeSig false "processDeclInput" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processDeclInput" ((PVar "src")) (EMatch (EApp (EVar "parseResult") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "e"))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EApp (EVar "processDeclParsed") (EVar "src")) (EApp (EVar "desugar") (EVar "raw"))))))
(DTypeSig false "mayFailAtInit" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "mayFailAtInit" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "mayFailAtInit") (EVar "d")))
(DFunDef false "mayFailAtInit" ((PCon "DFunDef" PWild PWild (PList) PWild PWild PWild)) (EVar "True"))
(DFunDef false "mayFailAtInit" ((PCon "DLetGroup" PWild PWild)) (EVar "True"))
(DFunDef false "mayFailAtInit" (PWild) (EVar "False"))
(DTypeSig false "scratchRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "scratchRoot" (PWild) (EApp (EApp (EVar "optionOr") (ELit (LString "/var/tmp/medaka-scratch"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SCRATCH")))))
(DTypeSig true "initFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "initFailure" ((PVar "medaka") (PVar "src")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "scratchRoot") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "creating the scratch root; a missing root fails the mktemp below, which is handled"))) (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "root"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka_repl_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out"))) (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/session.mdk")))) (DoLet false false (PVar "hasMain") (EApp (EApp (EVar "contains") (ELit (LString "main"))) (EUnOp "!" (EVar "knownNamesRef")))) (DoLet false false (PVar "mainDef") (EIf (EVar "hasMain") (ELit (LString "")) (ELit (LString "main = ()\n")))) (DoLet false false (PVar "failure") (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (EBinOp "++" (EBinOp "++" (EUnOp "!" (EVar "sessionSrcRef")) (EVar "src")) (EVar "mainDef"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommand") (EVar "medaka")) (EListLit (ELit (LString "run")) (EVar "file"))) (arm (PCon "Ok" (PTuple (PVar "rc") PWild (PVar "err"))) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rc") (ELit (LInt 0))) (EApp (EApp (EVar "hasSubstring") (ELit (LString "runtime error"))) (EVar "err"))) (EApp (EVar "Some") (EApp (EVar "trimAscii") (EApp (EApp (EApp (EVar "replaceAll") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (ELit (LString ""))) (EVar "err")))) (EVar "None"))) (arm (PCon "Err" PWild) () (EVar "None")))) (arm (PCon "Err" PWild) () (EVar "None")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the probe's temp dir; a leftover dir is harmless"))) (EApp (EApp (EVar "runCommand") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir"))))) (DoExpr (EVar "failure")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "processDeclParsed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "processDeclParsed" ((PVar "src") (PVar "newDecls")) (EMatch (EIf (EApp (EApp (EDictApp "any") (EVar "mayFailAtInit")) (EVar "newDecls")) (EApp (EApp (EVar "initFailure") (EApp (EVar "executablePath") (ELit LUnit))) (EVar "src")) (EVar "None")) (arm (PCon "Some" (PVar "msg")) () (EApp (EVar "printErr") (EVar "msg"))) (arm (PCon "None") () (EApp (EApp (EVar "acceptDecls") (EVar "src")) (EVar "newDecls")))))
(DTypeSig false "acceptDecls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "acceptDecls" ((PVar "src") (PVar "newDecls")) (EBlock (DoLet false false (PVar "combined") (EApp (EVar "combinedDecls") (EVar "newDecls"))) (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") (PVar "_bindings")) (EApp (EVar "runPipeline") (EVar "combined"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "mapIO_") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EBlock (DoLet false false (PVar "known") (EUnOp "!" (EVar "knownNamesRef"))) (DoLet false false (PVar "newSchemes") (EApp (EApp (EVar "userSchemes") (EVar "allSchemes")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "mapIO") (EVar "printNewScheme")) (EVar "newSchemes"))) (DoLet false false (PVar "typeAnns") (EApp (EVar "declTypeAnnotations") (EVar "newDecls"))) (DoExpr (EApp (EApp (EVar "mapIO_") (EVar "printTypeAnn")) (EVar "typeAnns"))) (DoLet false false (PVar "newNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "newSchemes")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "typeAnns")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "accumulatedRef")) (EBinOp "++" (EUnOp "!" (EVar "accumulatedRef")) (EVar "newDecls")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "knownNamesRef")) (EBinOp "++" (EVar "known") (EVar "newNames")))) (DoLet false false (PVar "newUserBindings") (EApp (EApp (EMethodRef "map") (EVar "schemeToBinding")) (EVar "newSchemes"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "userBindingsRef")) (EBinOp "++" (EUnOp "!" (EVar "userBindingsRef")) (EVar "newUserBindings")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "sessionSrcRef")) (EBinOp "++" (EUnOp "!" (EVar "sessionSrcRef")) (EVar "src"))))))))))
(DTypeSig false "printNewScheme" (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printNewScheme" ((PTuple (PVar "n") (PVar "s"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppScheme") (EVar "s")))) (ELit (LString "")))))
(DTypeSig false "printTypeAnn" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printTypeAnn" ((PTuple (PVar "kind") (PVar "name"))) (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "schemeToBinding" (TyFun (TyTuple (TyCon "String") (TyCon "Scheme")) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "schemeToBinding" ((PTuple (PVar "n") (PVar "s"))) (ETuple (EVar "n") (EApp (EVar "ppScheme") (EVar "s"))))
(DTypeSig false "replWrapPrefix" (TyCon "String"))
(DFunDef false "replWrapPrefix" () (ELit (LString "__repl__ () = ")))
(DTypeSig false "replWrap" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "replWrap" ((PVar "src")) (EBinOp "++" (EVar "replWrapPrefix") (EVar "src")))
(DTypeSig false "replWrapLen" (TyCon "Int"))
(DFunDef false "replWrapLen" () (EApp (EVar "stringLength") (EVar "replWrapPrefix")))
(DTypeSig true "replResultScheme" (TyFun (TyCon "Scheme") (TyApp (TyCon "Option") (TyCon "Scheme"))))
(DFunDef false "replResultScheme" ((PCon "Forall" (PVar "qs") (PVar "es") (PVar "auths") (PVar "residual") PWild (PVar "t"))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "res")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "qs")) (EVar "es")) (EVar "auths")) (EVar "residual")) (EVar "row")) (EVar "res")))) (arm PWild () (EVar "None"))))
(DTypeSig false "processExprInput" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processExprInput" ((PVar "src")) (EMatch (EApp (EVar "parseResult") (EApp (EVar "replWrap") (EVar "src"))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "printParseErr") (EVar "replWrapLen")) (EVar "e"))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EVar "processExprParsed") (EApp (EVar "desugar") (EVar "raw"))))))
(DTypeSig false "processExprParsed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processExprParsed" ((PVar "newDecls")) (EBlock (DoLet false false (PVar "combined") (EApp (EVar "combinedDecls") (EVar "newDecls"))) (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") (PVar "bindings")) (EApp (EVar "runPipeline") (EVar "combined"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "mapIO_") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EBlock (DoLet false false (PVar "valOpt") (EApp (EApp (EVar "lookupBinding") (ELit (LString "__repl__"))) (EVar "bindings"))) (DoLet false false (PVar "schemeOpt") (EApp (EApp (EVar "lookupScheme") (ELit (LString "__repl__"))) (EVar "allSchemes"))) (DoExpr (EMatch (ETuple (EVar "valOpt") (EVar "schemeOpt")) (arm (PTuple (PCon "Some" (PVar "v")) (PCon "Some" (PVar "scheme"))) () (EMatch (EApp (EVar "replResultScheme") (EVar "scheme")) (arm (PCon "Some" (PVar "rs")) () (EBlock (DoLet false false (PVar "vStr") (EApp (EVar "ppValue") (EApp (EVar "force") (EApp (EApp (EVar "applyValue") (EApp (EVar "force") (EVar "v"))) (EVar "VUnit"))))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "vStr"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppScheme") (EVar "rs")))) (ELit (LString ""))))))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (ELit LUnit))))))))))
(DTypeSig false "processTypeCmd" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "processTypeCmd" ((PVar "commandLen") (PVar "exprSrc")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "exprSrc"))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (EApp (EVar "ePutStrLn") (ELit (LString ":type requires an expression"))) (EMatch (EApp (EVar "parseResult") (EApp (EVar "replWrap") (EVar "exprSrc"))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "printParseErr") (EBinOp "-" (EVar "replWrapLen") (EVar "commandLen"))) (EVar "e"))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EVar "processTypeParsed") (EApp (EVar "desugar") (EVar "raw")))))))))
(DTypeSig false "processTypeParsed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processTypeParsed" ((PVar "newDecls")) (EBlock (DoLet false false (PVar "combined") (EApp (EVar "combinedDecls") (EVar "newDecls"))) (DoLet false false (PTuple (PVar "errs") (PVar "allSchemes") PWild) (EApp (EVar "runPipeline") (EVar "combined"))) (DoExpr (EMatch (EVar "errs") (arm (PCons (PVar "e") PWild) () (EApp (EApp (EVar "mapIO_") (EVar "printErr")) (EVar "errs"))) (arm (PList) () (EMatch (EApp (EApp (EVar "lookupScheme") (ELit (LString "__repl__"))) (EVar "allSchemes")) (arm (PCon "Some" (PVar "scheme")) () (EMatch (EApp (EVar "replResultScheme") (EVar "scheme")) (arm (PCon "Some" (PVar "rs")) () (EApp (EVar "putStrLn") (EApp (EVar "ppScheme") (EVar "rs")))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit))))))))
(DTypeSig false "processBrowse" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processBrowse" (PWild) (EBlock (DoLet false false (PVar "bindings") (EUnOp "!" (EVar "userBindingsRef"))) (DoExpr (EIf (EApp (EVar "listNull") (EVar "bindings")) (EApp (EVar "putStrLn") (ELit (LString "(no user-defined bindings)"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "sortByKey") (EVar "bindings"))) (DoExpr (EApp (EApp (EVar "mapIO_") (EVar "printBrowseLine")) (EVar "sorted"))))))))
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
(DFunDef false "insertSorted" ((PTuple (PVar "k") (PVar "v")) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "rest"))) (EIf (EBinOp "<=" (EVar "k") (EVar "k2")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EApp (EApp (EVar "insertSorted") (ETuple (EVar "k") (EVar "v"))) (EVar "rest"))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))
(DTypeSig false "processReset" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "processReset" (PWild) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "accumulatedRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "userBindingsRef")) (EListLit))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "sessionSrcRef")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "knownNamesRef")) (EUnOp "!" (EVar "preludeNamesRef")))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "Session reset"))))))
(DTypeSig false "processCommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "processCommand" ((PVar "cmd")) (EIf (EBinOp "||" (EBinOp "==" (EVar "cmd") (ELit (LString ":quit"))) (EBinOp "==" (EVar "cmd") (ELit (LString ":q")))) (EVar "False") (EIf (EBinOp "==" (EVar "cmd") (ELit (LString ":reset"))) (EBlock (DoExpr (EApp (EVar "processReset") (ELit LUnit))) (DoExpr (EVar "True"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "cmd") (ELit (LString ":browse"))) (EBinOp "==" (EVar "cmd") (ELit (LString ":env")))) (EBlock (DoExpr (EApp (EVar "processBrowse") (ELit LUnit))) (DoExpr (EVar "True"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":type"))) (EVar "cmd")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (EApp (EVar "stringLength") (EVar "cmd"))) (EVar "cmd"))) (DoExpr (EApp (EApp (EVar "processTypeCmd") (ELit (LInt 5))) (EVar "rest"))) (DoExpr (EVar "True"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":t "))) (EVar "cmd")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EApp (EVar "stringLength") (EVar "cmd"))) (EVar "cmd"))) (DoExpr (EApp (EApp (EVar "processTypeCmd") (ELit (LInt 3))) (EVar "rest"))) (DoExpr (EVar "True"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Unknown command: ")) (EVar "cmd")) (ELit (LString " (try :browse, :type, :reset, :quit)"))))) (DoExpr (EVar "True")))))))))
(DTypeSig true "replLoop" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "replLoop" (PWild) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka repl (:quit to exit, :reset to clear session)")))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))
(DTypeSig false "replLoopGo" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "replLoopGo" ((PVar "buf") (PVar "cont")) (EBlock (DoExpr (EApp (EVar "putStr") (EIf (EVar "cont") (ELit (LString "  ")) (ELit (LString "> "))))) (DoExpr (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PVar "newBuf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "buf"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "\n")))) (DoExpr (EIf (EApp (EVar "not") (EVar "cont")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "trimmed")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "trimmed")) (ELit (LString ":")))) (EBlock (DoLet false false (PVar "keepGoing") (EApp (EVar "processCommand") (EVar "trimmed"))) (DoExpr (EIf (EVar "keepGoing") (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")) (ELit LUnit)))) (EIf (EApp (EVar "needsMore") (EVar "newBuf")) (EApp (EApp (EVar "replLoopGo") (EVar "newBuf")) (EVar "True")) (EBlock (DoExpr (EApp (EVar "dispatchInput") (EVar "newBuf"))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))))) (EIf (EApp (EVar "needsMore") (EVar "newBuf")) (EApp (EApp (EVar "replLoopGo") (EVar "newBuf")) (EVar "True")) (EBlock (DoExpr (EApp (EVar "dispatchInput") (EVar "newBuf"))) (DoExpr (EApp (EApp (EVar "replLoopGo") (ELit (LString ""))) (EVar "False")))))))))))))
(DTypeSig false "dispatchInput" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dispatchInput" ((PVar "src")) (EBlock (DoLet false false (PVar "trimmed") (EApp (EVar "trimAscii") (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EVar "trimmed") (ELit (LString ""))) (ELit LUnit) (EIf (EApp (EVar "isDecl") (EVar "src")) (EApp (EVar "processDeclInput") (EVar "src")) (EApp (EVar "processExprInput") (EVar "src")))))))
