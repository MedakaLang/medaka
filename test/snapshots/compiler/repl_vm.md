# META
source_lines=606
stages=DESUGAR,MARK
# SOURCE
-- `medaka repl`. Each input is resolved, checked and compiled as one module of
-- a VM session (`repl_session`), linked against the standard library package
-- of this binary. Values live in the session between inputs, and a runtime
-- error is the failure of the input that raised it.
import frontend.ast.{Decl(..), Expr, ExternDecl(..), Loc}
import frontend.desugar_cache.{desugaredPrelude, preludeGeneration}
import frontend.parser.{
  ParseError, parseLocatedResult, parseErrorLine, parseErrorCol
}
import frontend.resolve.{ResolveWalk(..), keyedWalk}
import frontend.resolve_error.{ResError}
import frontend.resolve_trust.{ownClasses}
import backend.package_identity.{PackageIdentity}
import driver.diagnostics.{preludeDriveInputs}
import driver.stdlib_exports.{hintResErrors, stdlibExportsReader}
import driver.stage_diags.{resDiagText}
import driver.diag_text.{tcDiagText}
import driver.interface_files.{PreludeInputs(..), packageSourceDigests}
import driver.loader.{EntryTrust(..)}
import support.ordmap.{OrdMap, omEmpty, omLookup}
import ir.core_ir.{LinkedRows}
import tools.vm_run.{
  VmCompileInput, SessionObject(..), compileSessionObject, vmLinkVerdict
}
import tools.repl_compile.{TypedInput(..), checkInput}
import tools.repl_session.{
  ReplSession, ReplInput, openSession, prepareInput, prepareExpression,
  prepareQuery, acceptDeclarations, acceptExpression, runExpression, resultOnly,
  sessionRows, expressionScheme, sessionBindings, sessionTypeIdentity,
  linkedWith, checkedAs, prepareModule, acceptModule, holdsModule, inputMethods,
  LibraryModule(..), withLibraries
}
import types.publish.{ModDiags(..), PubScheme(..), TcReport(..), ppPubScheme}
import types.repr.{Mono(..), Scheme(..), normalize}
import types.target_profile.{selectedProfile}
import types.tc_types.{DriveInputs}
import tools.doctest.{hasUseDecls}
import tools.repl.{
  importRoots, importedModules, needsMore, printParseErr, replResultScheme
}
import list.{lookup, unique, span}
import string.{
  trimAscii,
  startsWith,
  toChars,
  fromChars,
}
import char.{isLowerAscii, isAlphaNumAscii}

-- What every input of a session is checked and compiled under.
public export data ReplHost = ReplHost {
  walk : ResolveWalk,
  settings : DriveInputs,
  compile : LinkedRows -> Option PackageIdentity -> VmCompileInput -> Result String SessionObject,
  libraries : String -> <IO, FileRead> Result String (List LibraryModule, List Decl),
  -- The stdlib modules that export any of the names given (`hintResErrors`).
  exportsFor : List String -> <IO> List (String, List String),
}

-- The modules the imports of [source] load under [roots], in dependency order:
-- those of the working directory's project, then the stdlib at [stdlibDir], whose
-- modules this binary links; and the declarations of [source], each import naming
-- its module by the id that module is held under.
loadLibraries : String ->
  List String ->
  Ref (OrdMap (List Decl)) ->
  String ->
  <IO> Result String (List LibraryModule, List Decl)
loadLibraries stdlibDir roots parsed source = do
  (modules, sources, entry) <- importedModules roots parsed source
  let library m =
    LibraryModule
      m.modId
      m.path
      (optionOr "" (omLookup m.path sources))
      m.decls
      (startsWith "\{stdlibDir}/" m.path)
  Ok (map library modules, entry)

-- The host over the prelude [prelude] of the stdlib at [stdlibDir], whose
-- session modules may reference internal-only externs when [trust] says so.
export
openHost : String ->
  PreludeInputs ->
  EntryTrust ->
  <IO, FileRead> Result String ReplHost
openHost stdlibDir prelude trust = do
  link <- vmLinkVerdict stdlibDir (_ => packageSourceDigests prelude [])
  let rsrc = prelude.pnRuntimeSrc
  let csrc = prelude.pnCoreSrc
  let keyed =
    keyedWalk
      (desugaredPrelude rsrc)
      (desugaredPrelude csrc)
      (preludeGeneration rsrc csrc)
  Ok ReplHost {
    walk = { keyed |
      rwAllowInternal = trust.etTrusted,
      rwClasses = ownClasses trust.etClass,
    },
    settings = preludeDriveInputs !selectedProfile rsrc csrc False [] [],
    compile = compileSessionObject stdlibDir link,
    libraries = loadLibraries stdlibDir (importRoots stdlibDir) (Ref omEmpty),
    exportsFor = stdlibExportsReader (importRoots stdlibDir),
  }

-- A session of [host] with nothing declared.
export
newSession : ReplHost -> <IO> Result String ReplSession
newSession host = openSession host.walk []

-- An expression is read as the body of a value binding, the source text after
-- `expressionPrefix`.
expressionPrefix : String
expressionPrefix = "main = "

expressionOffset : Int
expressionOffset = stringLength expressionPrefix

-- [source] read as an expression, with its location. An Err is the parse
-- error of that reading, or None when the text parses as something else.
expressionOf : String -> Result (Option ParseError) (Loc, Expr)
expressionOf source = match parseLocatedResult (expressionPrefix ++ source)
  Ok [DFunDef _ "main" [] body site _] => Ok (site, body)
  Ok _ => Err None
  Err e => Err (Some e)

reportLines : TcReport -> List String
reportLines report =
  unique
    (flatMap
        ((ModDiags { errors, ... }) => map tcDiagText errors)
        report.trDiagnostics
      ++ map (e => tcDiagText (snd e)) report.trResidual)

resolveLines : Result (List ResError) a -> Result (List String) a
resolveLines result = mapErr (map resDiagText) result

-- `resolveLines` for an input the user wrote, whose unbound names are told which
-- stdlib module exports them.
resolveHinted : ReplHost ->
  Result (List ResError) a ->
  <IO> Result (List String) a
resolveHinted host (Err errs) =
  Err (map resDiagText (hintResErrors host.exportsFor errs))
resolveHinted _ (Ok a) = Ok a

oneLine : Result String a -> Result (List String) a
oneLine result = mapErr (reason => [reason]) result

-- The checked input and its object, compiled against what [state] holds.
compiled : ReplHost ->
  ReplSession ->
  ReplInput ->
  Result (List String) (TypedInput, SessionObject)
compiled host state input = do
  typed <- mapErr reportLines (checkInput host.settings input)
  built <- oneLine
    (host.compile (sessionRows state) (sessionTypeIdentity state) typed.code)
  Ok (typed, built)

-- The scalar kind of a String result (`MDK_BC_KIND_STRING`).
stringKind : Int
stringKind = 10

-- The String expression [source] compiled over [scope], not yet evaluated.
rendering : ReplHost ->
  ReplSession ->
  String ->
  Result (List String) (ReplInput, SessionObject)
rendering host scope source = do
  (site, body) <- mapErr
    (_ => ["the result rendering does not parse"])
    (expressionOf source)
  input <- resolveLines (prepareExpression scope source site body)
  (_, built) <- compiled host scope input
  Ok (input, built)

-- The text a compiled `rendering` evaluates to, which the session does not
-- keep.
shown : (ReplInput, SessionObject) -> <IO> Result (List String) String
shown (input, built) = do
  value <- oneLine (runExpression input built.object)
  oneLine (vmValueScalar value stringKind)

rendered : ReplHost -> ReplSession -> String -> <IO> Result (List String) String
rendered host scope source = do
  prepared <- rendering host scope source
  shown prepared

wordChar : Char -> Bool
wordChar c = isAlphaNumAscii c || c == '_'

-- A character of a printed type that applies constructors to constructors
-- and variables and nothing else.
plainTypeChar : Char -> Bool
plainTypeChar c =
  wordChar c || c == ' ' || c == '(' || c == ')' || c == ',' || c == '.'

groundedWords : List Char -> List String
groundedWords [] = []
groundedWords (c :: rest) =
  if wordChar c then
    let (word, after) = span wordChar (c :: rest)
    (if isLowerAscii c then "Unit" else fromChars word) :: groundedWords after
  else
    fromChars [c] :: groundedWords rest

-- The printed type [text] with Unit for each of its variables. None when the
-- type holds an arrow, a row or a constraint: in a type of constructors and
-- variables alone, a word that starts in lower case is a variable.
groundedType : String -> Option String
groundedType text =
  let chars = toList (toChars text)
  if all plainTypeChar chars then
    Some (stringConcat (groundedWords chars))
  else
    None

-- The rendering of the expression [source] of the printed type [text], whose
-- variables no use fixes. `debug` needs an impl for each, and a value's
-- rendering does not depend on what an unconstrained variable stands for, so
-- the second reading takes Unit for each.
renderingAtAnyType : ReplHost ->
  ReplSession ->
  String ->
  String ->
  Result (List String) (ReplInput, SessionObject)
renderingAtAnyType host state source text =
  match rendering host state "debug (\{source})"
    Ok prepared => Ok prepared
    Err unrendered => match groundedType text
      Some grounded => rendering host state "debug ((\{source}) : \{grounded})"
      None => Err unrendered

isFunction : PubScheme -> Bool
isFunction published = match published.psScheme
  Forall _ _ _ _ _ t => match normalize t
    TFun _ _ _ => True
    _ => False

-- The line of a result of type [scheme]: nothing for Unit, and the type alone
-- when the value has no rendering.
resultLine : String -> Result (List String) String -> List String
resultLine "Unit" _ = []
resultLine scheme (Ok text) = ["\{text} : \{scheme}"]
resultLine scheme (Err _) = ["_ : \{scheme}"]

-- The type of the expression checked as [typed], read off the unit function
-- it was compiled as.
unsavedScheme : TypedInput -> Option PubScheme
unsavedScheme typed = do
  wrapper <- lookup "$replValue" typed.published
  replResultScheme wrapper

schemeText : Option PubScheme -> String
schemeText (Some scheme) = ppPubScheme scheme
schemeText None = "?"

-- An expression whose type the session cannot keep is evaluated and printed,
-- and `it` stays what it was.
unsaved : ReplHost ->
  ReplSession ->
  String ->
  ReplInput ->
  TypedInput ->
  SessionObject ->
  <IO> Result (List String) (ReplSession, List String)
unsaved host state source input typed built =
  let scheme = unsavedScheme typed
  let text = schemeText scheme
  if option False isFunction scheme then do
    _ <- oneLine (runExpression input built.object)
    Ok (state, resultLine text (Ok "<closure>"))
  else match renderingAtAnyType host state (trimAscii source) text
    Ok prepared => do
      value <- shown prepared
      Ok (state, resultLine text (Ok value))
    Err _ => do
      _ <- oneLine (runExpression input built.object)
      Ok (state, resultLine text (Err []))

-- The type of [body] as general as its text is, which is not evaluated.
generalScheme : ReplHost ->
  ReplSession ->
  String ->
  Loc ->
  Expr ->
  <IO> Result (List String) (Option PubScheme)
generalScheme host state source site body = do
  input <- resolveHinted host (prepareQuery state source site body)
  typed <- mapErr reportLines (checkInput host.settings input)
  Ok (unsavedScheme typed)

-- An expression that failed its check with [failure] because nothing at the
-- prompt says which impl its constraints take. A function is printed by its
-- general type; any other value has no type to be evaluated at.
unapplied : ReplHost ->
  ReplSession ->
  String ->
  Loc ->
  Expr ->
  List String ->
  <IO> Result (List String) (ReplSession, List String)
unapplied host state source site body failure =
  match generalScheme host state source site body
    Ok (Some scheme) =>
      if isFunction scheme then
        Ok (state, resultLine (ppPubScheme scheme) (Ok "<closure>"))
      else
        Err failure
    _ => Err failure

-- The session after evaluating the expression [body], with the line to print:
-- the value and its type, a function as `<closure>`, or the type alone when
-- the value has no rendering.
export
evaluate : ReplHost ->
  ReplSession ->
  String ->
  Loc ->
  Expr ->
  <IO> Result (List String) (ReplSession, List String)
evaluate host state source site body = do
  input <- resolveHinted host (prepareExpression state source site body)
  match compiled host state input
    Err failure => unapplied host state source site body failure
    Ok (typed, built) => match expressionScheme input typed.checked
      Err _ => unsaved host state source input typed built
      Ok scheme => do
        (next, _) <- oneLine (acceptExpression input built.object typed.checked)
        if isFunction scheme then
          -- `it` holds the function at the type its constraints default to;
          -- the line is the type of the expression.
          let general = optionOr scheme (unsavedScheme typed)
          Ok (next, resultLine (ppPubScheme general) (Ok "<closure>"))
        else
          -- The prelude's `debug` renders the result whatever the session
          -- has since bound under that name.
          Ok (
            next,
            resultLine
              (ppPubScheme scheme)
              (rendered host (resultOnly next) "debug it"),
          )

-- The type of the expression [body], which is not evaluated.
export
typeOf : ReplHost ->
  ReplSession ->
  String ->
  Loc ->
  Expr ->
  <IO> Result (List String) String
typeOf host state source site body =
  map schemeText (generalScheme host state source site body)

declaredLine : Decl -> Option String
declaredLine (DData { dataName = name }) = Some "type \{name}"
declaredLine (DNewtype { newtypeName = name }) = Some "type \{name}"
declaredLine (DInterface { name = name, ... }) = Some "interface \{name}"
declaredLine (DAttrib _ inner) = declaredLine inner
declaredLine _ = None

valueLine : (String, PubScheme) -> String
valueLine (name, scheme) = "val \{name} : \{ppPubScheme scheme}"

-- [state] holding the modules the imports of [parsed] load, with [parsed] as
-- the load leaves it, each import naming its module by the id the session holds
-- it under. The modules stay held when the input that asked for them is refused.
export
holdingImports : ReplHost ->
  ReplSession ->
  String ->
  List Decl ->
  <IO, FileRead> Result (List String) (ReplSession, List Decl)
holdingImports host state source parsed =
  if hasUseDecls parsed then do
    (modules, keyed) <- oneLine (host.libraries source)
    held <- holdingModules host state modules
    Ok (held, keyed)
  else
    Ok (state, parsed)

-- [state] holding each of [modules], which come in dependency order: a module
-- of the linked standard library by its package rows, any other compiled from
-- its source as a session input of its own, once.
holdingModules : ReplHost ->
  ReplSession ->
  List LibraryModule ->
  <IO> Result (List String) ReplSession
holdingModules _ state [] = Ok state
holdingModules host state (m :: rest) =
  if m.libraryLinked then do
    next <- resolveLines (withLibraries [m] state)
    holdingModules host next rest
  else if holdsModule m.libraryId state then
    holdingModules host state rest
  else do
    next <- mapErr
      (map (line => "\{m.libraryPath}: \{line}"))
      (holdingSource host state m)
    holdingModules host next rest

holdingSource : ReplHost ->
  ReplSession ->
  LibraryModule ->
  <IO> Result (List String) ReplSession
holdingSource host state m = do
  _ <- refuseForeign m.libraryDecls
  input <- resolveHinted host (prepareModule state m)
  (typed, built) <- compiled host state input
  accepted <- oneLine
    (acceptModule
      (checkedAs typed.current typed.evidence input)
      built.object
      typed.published)
  Ok (linkedWith built.instances built.identity accepted)

-- An `extern` outside the standard library is a foreign function, and the VM
-- the session runs on calls none.
refuseForeign : List Decl -> Result (List String) Unit
refuseForeign decls = match filterMap foreignName decls
  [] => Ok ()
  names => Err (map foreignRefusal names)

foreignName : Decl -> Option String
foreignName (DExtern d) = Some d.edName
foreignName (DAttrib _ inner) = foreignName inner
foreignName _ = None

foreignRefusal : String -> String
foreignRefusal name =
  "`\{name}` is a foreign function, and the REPL calls no C or JavaScript; declare it in a file and build the program that uses it with `medaka build`"

-- The line of the value [name] an input declared with [scheme]. A method's
-- published scheme leaves its interface's constraint out, so its line is the
-- type an input after the declaration reads it at.
declaredValueLine : ReplHost ->
  ReplSession ->
  List String ->
  (String, PubScheme) ->
  <IO> String
declaredValueLine host next methods (name, scheme) =
  if elem name methods then match expressionOf name
    Ok (site, body) => match typeOf host next name site body
      Ok text => "val \{name} : \{text}"
      Err _ => valueLine (name, scheme)
    Err _ => valueLine (name, scheme)
  else
    valueLine (name, scheme)

-- The session after the declarations [parsed], with a line for each value,
-- type and interface they declare. [state] holds the modules they import, and
-- [parsed] names them as it does (`holdingImports`).
export
declare : ReplHost ->
  ReplSession ->
  String ->
  List Decl ->
  <IO> Result (List String) (ReplSession, List String)
declare host state source parsed = do
  _ <- refuseForeign parsed
  input <- resolveHinted host (prepareInput state source parsed)
  (typed, built) <- compiled host state input
  accepted <- oneLine
    (acceptDeclarations
      (checkedAs typed.current typed.evidence input)
      built.object
      typed.published)
  let next = linkedWith built.instances built.identity accepted
  Ok (
    next,
    map (declaredValueLine host next (inputMethods input)) typed.published
      ++ filterMap declaredLine parsed,
  )

-- A line for each value the session binds, in name order. The last result is
-- no declaration of the user's.
export
browse : ReplSession -> List String
browse state =
  map valueLine (filter ((name, _) => name /= "it") (sessionBindings state))

-- ── The prompt ────────────────────────────────────────────────────────────
printErr : String -> <IO> Unit
printErr message = ePutStrLn "<repl>: \{message}"

-- An input that is neither an expression nor declarations reports whichever
-- reading got further.
printInputError : ParseError -> ParseError -> <IO> Unit
printInputError declError exprError =
  let declLine = parseErrorLine declError
  let exprLine = parseErrorLine exprError
  let prefix = if exprLine == 1 then expressionOffset else 0
  let exprCol = parseErrorCol exprError - prefix
  if declLine > exprLine
    || declLine == exprLine && parseErrorCol declError > exprCol then
    printParseErr 0 declError
  else
    printParseErr expressionOffset exprError

-- [state] after a step: the session the step left once its lines are printed,
-- or [state] itself once its errors are.
settled : ReplSession ->
  Result (List String) (ReplSession, List String) ->
  <IO> ReplSession
settled _ (Ok (next, lines)) =
  each putStrLn lines
  next
settled state (Err errors) =
  each printErr errors
  state

-- The session after the input [source]: an expression is evaluated, anything
-- else is declared. A bare annotation such as `x : Int` is also a file-level
-- signature; at the prompt it asks for the value of the annotated expression.
dispatchInput : ReplHost -> ReplSession -> String -> <IO, FileRead> ReplSession
dispatchInput host state source =
  if trimAscii source == "" then
    state
  else match expressionOf source
    Ok (site, body) => settled state (evaluate host state source site body)
    Err exprError => match parseLocatedResult source
      Ok [] => state
      Ok decls => match holdingImports host state source decls
        Ok (held, keyed) => settled held (declare host held source keyed)
        Err errors =>
          each printErr errors
          state
      Err declError =>
        match exprError
          Some e => printInputError declError e
          None => printParseErr 0 declError
        state

typeCommand : ReplHost -> ReplSession -> Int -> String -> <IO> Unit
typeCommand host state commandLength source =
  if trimAscii source == "" then
    ePutStrLn ":type requires an expression"
  else match expressionOf source
    Err (Some e) => printParseErr (expressionOffset - commandLength) e
    Err None => ePutStrLn ":type requires an expression"
    Ok (site, body) => match typeOf host state source site body
      Ok text => putStrLn text
      Err errors => each printErr errors

browseCommand : ReplSession -> <IO> Unit
browseCommand state = match browse state
  [] => putStrLn "(no user-defined bindings)"
  lines => each putStrLn lines

resetCommand : ReplHost -> ReplSession -> <IO> ReplSession
resetCommand host state = match newSession host
  Ok fresh =>
    putStrLn "Session reset"
    fresh
  Err reason =>
    printErr reason
    state

-- The session after the command [command], or None to leave the prompt.
runCommand : ReplHost -> ReplSession -> String -> <IO> Option ReplSession
runCommand host state command =
  if command == ":quit" || command == ":q" then
    None
  else if command == ":reset" then
    Some (resetCommand host state)
  else if command == ":browse" || command == ":env" then
    browseCommand state
    Some state
  else if startsWith ":type" command then
    typeCommand host state 5 (stringSlice 5 (stringLength command) command)
    Some state
  else if startsWith ":t " command then
    typeCommand host state 3 (stringSlice 3 (stringLength command) command)
    Some state
  else
    ePutStrLn "Unknown command: \{command} (try :browse, :type, :reset, :quit)"
    Some state

-- Reads inputs until end of input or `:quit`. A line that leaves its input
-- open (`needsMore`) continues it under the `  ` prompt.
export
sessionLoop : ReplHost -> ReplSession -> <IO, FileRead> Unit
sessionLoop host state =
  putStrLn "medaka repl (:quit to exit, :reset to clear session)"
  prompt host state ""

prompt : ReplHost -> ReplSession -> String -> <IO, FileRead> Unit
prompt host state pending =
  putStr (if pending == "" then "> " else "  ")
  match readLineOpt ()
    None => ()
    Some line =>
      let command = trimAscii line
      if pending == ""
        && startsWith ":" command then match runCommand host state command
        Some next => prompt host next ""
        None => ()
      else
        let source = "\{pending}\{line}\n"
        if needsMore source then
          prompt host state source
        else
          prompt host (dispatchInput host state source) ""
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false) (mem "ExternDecl" true) (mem "Loc" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" true) (mem "keyedWalk" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "ownClasses" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "preludeDriveInputs" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrors" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "resDiagText" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "tcDiagText" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "packageSourceDigests" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "EntryTrust" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedRows" false))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "VmCompileInput" false) (mem "SessionObject" true) (mem "compileSessionObject" false) (mem "vmLinkVerdict" false))))
(DUse false (UseGroup ("tools" "repl_compile") ((mem "TypedInput" true) (mem "checkInput" false))))
(DUse false (UseGroup ("tools" "repl_session") ((mem "ReplSession" false) (mem "ReplInput" false) (mem "openSession" false) (mem "prepareInput" false) (mem "prepareExpression" false) (mem "prepareQuery" false) (mem "acceptDeclarations" false) (mem "acceptExpression" false) (mem "runExpression" false) (mem "resultOnly" false) (mem "sessionRows" false) (mem "expressionScheme" false) (mem "sessionBindings" false) (mem "sessionTypeIdentity" false) (mem "linkedWith" false) (mem "checkedAs" false) (mem "prepareModule" false) (mem "acceptModule" false) (mem "holdsModule" false) (mem "inputMethods" false) (mem "LibraryModule" true) (mem "withLibraries" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" true) (mem "PubScheme" true) (mem "TcReport" true) (mem "ppPubScheme" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "hasUseDecls" false))))
(DUse false (UseGroup ("tools" "repl") ((mem "importRoots" false) (mem "importedModules" false) (mem "needsMore" false) (mem "printParseErr" false) (mem "replResultScheme" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "unique" false) (mem "span" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false) (mem "startsWith" false) (mem "toChars" false) (mem "fromChars" false))))
(DUse false (UseGroup ("char") ((mem "isLowerAscii" false) (mem "isAlphaNumAscii" false))))
(DData Public "ReplHost" () ((variant "ReplHost" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "settings" (TyCon "DriveInputs")) (field "compile" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "Option") (TyCon "PackageIdentity")) (TyFun (TyCon "VmCompileInput") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "SessionObject")))))) (field "libraries" (TyFun (TyCon "String") (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "LibraryModule")) (TyApp (TyCon "List") (TyCon "Decl"))))))) (field "exportsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))) ())
(DTypeSig false "loadLibraries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "LibraryModule")) (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadLibraries" ((PVar "stdlibDir") (PVar "roots") (PVar "parsed") (PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "importedModules") (EVar "roots")) (EVar "parsed")) (EVar "source"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "modules") (PVar "sources") (PVar "entry")) () (ELet false (PVar "library") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EApp (EVar "LibraryModule") (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "path")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "path")) (EVar "sources")))) (EFieldAccess (EVar "m") "decls")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/")))) (EFieldAccess (EVar "m") "path")))) (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "map") (EVar "library")) (EVar "modules")) (EVar "entry")))))))))
(DTypeSig true "openHost" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "EntryTrust") (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplHost")))))))
(DFunDef false "openHost" ((PVar "stdlibDir") (PVar "prelude") (PVar "trust")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLinkVerdict") (EVar "stdlibDir")) (ELam (PWild) (EApp (EApp (EVar "packageSourceDigests") (EVar "prelude")) (EListLit))))) (ELam ((PVar "link")) (ELet false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc") (ELet false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc") (ELet false (PVar "keyed") (EApp (EApp (EApp (EVar "keyedWalk") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc"))) (EApp (EVar "Ok") (ERecordCreate "ReplHost" ((fa "walk" (ERecordUpdate (EVar "keyed") ((fa "rwAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "rwClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass")))))) (fa "settings" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "preludeDriveInputs") (EUnOp "!" (EVar "selectedProfile"))) (EVar "rsrc")) (EVar "csrc")) (EVar "False")) (EListLit)) (EListLit))) (fa "compile" (EApp (EApp (EVar "compileSessionObject") (EVar "stdlibDir")) (EVar "link"))) (fa "libraries" (EApp (EApp (EApp (EVar "loadLibraries") (EVar "stdlibDir")) (EApp (EVar "importRoots") (EVar "stdlibDir"))) (EApp (EVar "Ref") (EVar "omEmpty")))) (fa "exportsFor" (EApp (EVar "stdlibExportsReader") (EApp (EVar "importRoots") (EVar "stdlibDir")))))))))))))
(DTypeSig true "newSession" (TyFun (TyCon "ReplHost") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))
(DFunDef false "newSession" ((PVar "host")) (EApp (EApp (EVar "openSession") (EFieldAccess (EVar "host") "walk")) (EListLit)))
(DTypeSig false "expressionPrefix" (TyCon "String"))
(DFunDef false "expressionPrefix" () (ELit (LString "main = ")))
(DTypeSig false "expressionOffset" (TyCon "Int"))
(DFunDef false "expressionOffset" () (EApp (EVar "stringLength") (EVar "expressionPrefix")))
(DTypeSig false "expressionOf" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "ParseError"))) (TyTuple (TyCon "Loc") (TyCon "Expr")))))
(DFunDef false "expressionOf" ((PVar "source")) (EMatch (EApp (EVar "parseLocatedResult") (EBinOp "++" (EVar "expressionPrefix") (EVar "source"))) (arm (PCon "Ok" (PList (PCon "DFunDef" PWild (PLit (LString "main")) (PList) (PVar "body") (PVar "site") PWild))) () (EApp (EVar "Ok") (ETuple (EVar "site") (EVar "body")))) (arm (PCon "Ok" PWild) () (EApp (EVar "Err") (EVar "None"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Some") (EVar "e"))))))
(DTypeSig false "reportLines" (TyFun (TyCon "TcReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reportLines" ((PVar "report")) (EApp (EVar "unique") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PRec "ModDiags" ((rf "errors" None)) true)) (EApp (EApp (EVar "map") (EVar "tcDiagText")) (EVar "errors")))) (EFieldAccess (EVar "report") "trDiagnostics")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "tcDiagText") (EApp (EVar "snd") (EVar "e"))))) (EFieldAccess (EVar "report") "trResidual")))))
(DTypeSig false "resolveLines" (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyVar "a"))))
(DFunDef false "resolveLines" ((PVar "result")) (EApp (EApp (EVar "mapErr") (EApp (EVar "map") (EVar "resDiagText"))) (EVar "result")))
(DTypeSig false "resolveHinted" (TyFun (TyCon "ReplHost") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyVar "a")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyVar "a"))))))
(DFunDef false "resolveHinted" ((PVar "host") (PCon "Err" (PVar "errs"))) (EApp (EVar "Err") (EApp (EApp (EVar "map") (EVar "resDiagText")) (EApp (EApp (EVar "hintResErrors") (EFieldAccess (EVar "host") "exportsFor")) (EVar "errs")))))
(DFunDef false "resolveHinted" (PWild (PCon "Ok" (PVar "a"))) (EApp (EVar "Ok") (EVar "a")))
(DTypeSig false "oneLine" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyVar "a"))))
(DFunDef false "oneLine" ((PVar "result")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EListLit (EVar "reason")))) (EVar "result")))
(DTypeSig false "compiled" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "ReplInput") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "TypedInput") (TyCon "SessionObject")))))))
(DFunDef false "compiled" ((PVar "host") (PVar "state") (PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "reportLines")) (EApp (EApp (EVar "checkInput") (EFieldAccess (EVar "host") "settings")) (EVar "input")))) (ELam ((PVar "typed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EApp (EFieldAccess (EVar "host") "compile") (EApp (EVar "sessionRows") (EVar "state"))) (EApp (EVar "sessionTypeIdentity") (EVar "state"))) (EFieldAccess (EVar "typed") "code")))) (ELam ((PVar "built")) (EApp (EVar "Ok") (ETuple (EVar "typed") (EVar "built"))))))))
(DTypeSig false "stringKind" (TyCon "Int"))
(DFunDef false "stringKind" () (ELit (LInt 10)))
(DTypeSig false "rendering" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplInput") (TyCon "SessionObject")))))))
(DFunDef false "rendering" ((PVar "host") (PVar "scope") (PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam (PWild) (EListLit (ELit (LString "the result rendering does not parse"))))) (EApp (EVar "expressionOf") (EVar "source")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "site") (PVar "body")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "resolveLines") (EApp (EApp (EApp (EApp (EVar "prepareExpression") (EVar "scope")) (EVar "source")) (EVar "site")) (EVar "body")))) (ELam ((PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compiled") (EVar "host")) (EVar "scope")) (EVar "input"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "built")) () (EApp (EVar "Ok") (ETuple (EVar "input") (EVar "built"))))))))))))))
(DTypeSig false "shown" (TyFun (TyTuple (TyCon "ReplInput") (TyCon "SessionObject")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "shown" ((PTuple (PVar "input") (PVar "built"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EVar "runExpression") (EVar "input")) (EFieldAccess (EVar "built") "object")))) (ELam ((PVar "value")) (EApp (EVar "oneLine") (EApp (EApp (EVar "vmValueScalar") (EVar "value")) (EVar "stringKind"))))))
(DTypeSig false "rendered" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))))))
(DFunDef false "rendered" ((PVar "host") (PVar "scope") (PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rendering") (EVar "host")) (EVar "scope")) (EVar "source"))) (ELam ((PVar "prepared")) (EApp (EVar "shown") (EVar "prepared")))))
(DTypeSig false "wordChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "wordChar" ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DTypeSig false "plainTypeChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "plainTypeChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "wordChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "c") (ELit (LChar "(")))) (EBinOp "==" (EVar "c") (ELit (LChar ")")))) (EBinOp "==" (EVar "c") (ELit (LChar ",")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
(DTypeSig false "groundedWords" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "groundedWords" ((PList)) (EListLit))
(DFunDef false "groundedWords" ((PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "wordChar") (EVar "c")) (EBlock (DoLet false false (PTuple (PVar "word") (PVar "after")) (EApp (EApp (EVar "span") (EVar "wordChar")) (EBinOp "::" (EVar "c") (EVar "rest")))) (DoExpr (EBinOp "::" (EIf (EApp (EVar "isLowerAscii") (EVar "c")) (ELit (LString "Unit")) (EApp (EVar "fromChars") (EVar "word"))) (EApp (EVar "groundedWords") (EVar "after"))))) (EBinOp "::" (EApp (EVar "fromChars") (EListLit (EVar "c"))) (EApp (EVar "groundedWords") (EVar "rest")))))
(DTypeSig false "groundedType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "groundedType" ((PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "toList") (EApp (EVar "toChars") (EVar "text")))) (DoExpr (EIf (EApp (EApp (EVar "all") (EVar "plainTypeChar")) (EVar "chars")) (EApp (EVar "Some") (EApp (EVar "stringConcat") (EApp (EVar "groundedWords") (EVar "chars")))) (EVar "None")))))
(DTypeSig false "renderingAtAnyType" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplInput") (TyCon "SessionObject"))))))))
(DFunDef false "renderingAtAnyType" ((PVar "host") (PVar "state") (PVar "source") (PVar "text")) (EMatch (EApp (EApp (EApp (EVar "rendering") (EVar "host")) (EVar "state")) (EBinOp "++" (EBinOp "++" (ELit (LString "debug (")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString ")")))) (arm (PCon "Ok" (PVar "prepared")) () (EApp (EVar "Ok") (EVar "prepared"))) (arm (PCon "Err" (PVar "unrendered")) () (EMatch (EApp (EVar "groundedType") (EVar "text")) (arm (PCon "Some" (PVar "grounded")) () (EApp (EApp (EApp (EVar "rendering") (EVar "host")) (EVar "state")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "debug ((")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString ") : "))) (EApp (EVar "$core.display") (EVar "grounded"))) (ELit (LString ")"))))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "unrendered")))))))
(DTypeSig false "isFunction" (TyFun (TyCon "PubScheme") (TyCon "Bool")))
(DFunDef false "isFunction" ((PVar "published")) (EMatch (EFieldAccess (EVar "published") "psScheme") (arm (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t")) () (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DTypeSig false "resultLine" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "resultLine" ((PLit (LString "Unit")) PWild) (EListLit))
(DFunDef false "resultLine" ((PVar "scheme") (PCon "Ok" (PVar "text"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "scheme"))) (ELit (LString "")))))
(DFunDef false "resultLine" ((PVar "scheme") (PCon "Err" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "_ : ")) (EApp (EVar "$core.display") (EVar "scheme"))) (ELit (LString "")))))
(DTypeSig false "unsavedScheme" (TyFun (TyCon "TypedInput") (TyApp (TyCon "Option") (TyCon "PubScheme"))))
(DFunDef false "unsavedScheme" ((PVar "typed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (ELit (LString "$replValue"))) (EFieldAccess (EVar "typed") "published"))) (ELam ((PVar "wrapper")) (EApp (EVar "replResultScheme") (EVar "wrapper")))))
(DTypeSig false "schemeText" (TyFun (TyApp (TyCon "Option") (TyCon "PubScheme")) (TyCon "String")))
(DFunDef false "schemeText" ((PCon "Some" (PVar "scheme"))) (EApp (EVar "ppPubScheme") (EVar "scheme")))
(DFunDef false "schemeText" ((PCon "None")) (ELit (LString "?")))
(DTypeSig false "unsaved" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "ReplInput") (TyFun (TyCon "TypedInput") (TyFun (TyCon "SessionObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "unsaved" ((PVar "host") (PVar "state") (PVar "source") (PVar "input") (PVar "typed") (PVar "built")) (EBlock (DoLet false false (PVar "scheme") (EApp (EVar "unsavedScheme") (EVar "typed"))) (DoLet false false (PVar "text") (EApp (EVar "schemeText") (EVar "scheme"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "isFunction")) (EVar "scheme")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EVar "runExpression") (EVar "input")) (EFieldAccess (EVar "built") "object")))) (ELam (PWild) (EApp (EVar "Ok") (ETuple (EVar "state") (EApp (EApp (EVar "resultLine") (EVar "text")) (EApp (EVar "Ok") (ELit (LString "<closure>")))))))) (EMatch (EApp (EApp (EApp (EApp (EVar "renderingAtAnyType") (EVar "host")) (EVar "state")) (EApp (EVar "trimAscii") (EVar "source"))) (EVar "text")) (arm (PCon "Ok" (PVar "prepared")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "shown") (EVar "prepared"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ETuple (EVar "state") (EApp (EApp (EVar "resultLine") (EVar "text")) (EApp (EVar "Ok") (EVar "value")))))))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EVar "runExpression") (EVar "input")) (EFieldAccess (EVar "built") "object")))) (ELam (PWild) (EApp (EVar "Ok") (ETuple (EVar "state") (EApp (EApp (EVar "resultLine") (EVar "text")) (EApp (EVar "Err") (EListLit)))))))))))))
(DTypeSig false "generalScheme" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "PubScheme"))))))))))
(DFunDef false "generalScheme" ((PVar "host") (PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveHinted") (EVar "host")) (EApp (EApp (EApp (EApp (EVar "prepareQuery") (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")))) (ELam ((PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "reportLines")) (EApp (EApp (EVar "checkInput") (EFieldAccess (EVar "host") "settings")) (EVar "input")))) (ELam ((PVar "typed")) (EApp (EVar "Ok") (EApp (EVar "unsavedScheme") (EVar "typed"))))))))
(DTypeSig false "unapplied" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "unapplied" ((PVar "host") (PVar "state") (PVar "source") (PVar "site") (PVar "body") (PVar "failure")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "generalScheme") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")) (arm (PCon "Ok" (PCon "Some" (PVar "scheme"))) () (EIf (EApp (EVar "isFunction") (EVar "scheme")) (EApp (EVar "Ok") (ETuple (EVar "state") (EApp (EApp (EVar "resultLine") (EApp (EVar "ppPubScheme") (EVar "scheme"))) (EApp (EVar "Ok") (ELit (LString "<closure>")))))) (EApp (EVar "Err") (EVar "failure")))) (arm PWild () (EApp (EVar "Err") (EVar "failure")))))
(DTypeSig true "evaluate" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "evaluate" ((PVar "host") (PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveHinted") (EVar "host")) (EApp (EApp (EApp (EApp (EVar "prepareExpression") (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")))) (ELam ((PVar "input")) (EMatch (EApp (EApp (EApp (EVar "compiled") (EVar "host")) (EVar "state")) (EVar "input")) (arm (PCon "Err" (PVar "failure")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unapplied") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")) (EVar "failure"))) (arm (PCon "Ok" (PTuple (PVar "typed") (PVar "built"))) () (EMatch (EApp (EApp (EVar "expressionScheme") (EVar "input")) (EFieldAccess (EVar "typed") "checked")) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsaved") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "input")) (EVar "typed")) (EVar "built"))) (arm (PCon "Ok" (PVar "scheme")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EApp (EVar "acceptExpression") (EVar "input")) (EFieldAccess (EVar "built") "object")) (EFieldAccess (EVar "typed") "checked")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "next") PWild) () (EIf (EApp (EVar "isFunction") (EVar "scheme")) (EBlock (DoLet false false (PVar "general") (EApp (EApp (EVar "optionOr") (EVar "scheme")) (EApp (EVar "unsavedScheme") (EVar "typed")))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "next") (EApp (EApp (EVar "resultLine") (EApp (EVar "ppPubScheme") (EVar "general"))) (EApp (EVar "Ok") (ELit (LString "<closure>")))))))) (EApp (EVar "Ok") (ETuple (EVar "next") (EApp (EApp (EVar "resultLine") (EApp (EVar "ppPubScheme") (EVar "scheme"))) (EApp (EApp (EApp (EVar "rendered") (EVar "host")) (EApp (EVar "resultOnly") (EVar "next"))) (ELit (LString "debug it"))))))))))))))))))
(DTypeSig true "typeOf" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))))))))
(DFunDef false "typeOf" ((PVar "host") (PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EApp (EApp (EVar "map") (EVar "schemeText")) (EApp (EApp (EApp (EApp (EApp (EVar "generalScheme") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body"))))
(DTypeSig false "declaredLine" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declaredLine" ((PRec "DData" ((rf "dataName" (PVar "name"))) false)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DFunDef false "declaredLine" ((PRec "DNewtype" ((rf "newtypeName" (PVar "name"))) false)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DFunDef false "declaredLine" ((PRec "DInterface" ((rf "name" (PVar "name"))) true)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DFunDef false "declaredLine" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaredLine") (EVar "inner")))
(DFunDef false "declaredLine" (PWild) (EVar "None"))
(DTypeSig false "valueLine" (TyFun (TyTuple (TyCon "String") (TyCon "PubScheme")) (TyCon "String")))
(DFunDef false "valueLine" ((PTuple (PVar "name") (PVar "scheme"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EVar "scheme")))) (ELit (LString ""))))
(DTypeSig true "holdingImports" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "holdingImports" ((PVar "host") (PVar "state") (PVar "source") (PVar "parsed")) (EIf (EApp (EVar "hasUseDecls") (EVar "parsed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EFieldAccess (EVar "host") "libraries") (EVar "source")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "modules") (PVar "keyed")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "holdingModules") (EVar "host")) (EVar "state")) (EVar "modules"))) (ELam ((PVar "held")) (EApp (EVar "Ok") (ETuple (EVar "held") (EVar "keyed"))))))))) (EApp (EVar "Ok") (ETuple (EVar "state") (EVar "parsed")))))
(DTypeSig false "holdingModules" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "LibraryModule")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "ReplSession")))))))
(DFunDef false "holdingModules" (PWild (PVar "state") (PList)) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "holdingModules" ((PVar "host") (PVar "state") (PCons (PVar "m") (PVar "rest"))) (EIf (EFieldAccess (EVar "m") "libraryLinked") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "resolveLines") (EApp (EApp (EVar "withLibraries") (EListLit (EVar "m"))) (EVar "state")))) (ELam ((PVar "next")) (EApp (EApp (EApp (EVar "holdingModules") (EVar "host")) (EVar "next")) (EVar "rest")))) (EIf (EApp (EApp (EVar "holdsModule") (EFieldAccess (EVar "m") "libraryId")) (EVar "state")) (EApp (EApp (EApp (EVar "holdingModules") (EVar "host")) (EVar "state")) (EVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "map") (ELam ((PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "libraryPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "holdingSource") (EVar "host")) (EVar "state")) (EVar "m")))) (ELam ((PVar "next")) (EApp (EApp (EApp (EVar "holdingModules") (EVar "host")) (EVar "next")) (EVar "rest")))))))
(DTypeSig false "holdingSource" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "LibraryModule") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "ReplSession")))))))
(DFunDef false "holdingSource" ((PVar "host") (PVar "state") (PVar "m")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "refuseForeign") (EFieldAccess (EVar "m") "libraryDecls"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveHinted") (EVar "host")) (EApp (EApp (EVar "prepareModule") (EVar "state")) (EVar "m")))) (ELam ((PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compiled") (EVar "host")) (EVar "state")) (EVar "input"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "typed") (PVar "built")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EApp (EVar "acceptModule") (EApp (EApp (EApp (EVar "checkedAs") (EFieldAccess (EVar "typed") "current")) (EFieldAccess (EVar "typed") "evidence")) (EVar "input"))) (EFieldAccess (EVar "built") "object")) (EFieldAccess (EVar "typed") "published")))) (ELam ((PVar "accepted")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "linkedWith") (EFieldAccess (EVar "built") "instances")) (EFieldAccess (EVar "built") "identity")) (EVar "accepted"))))))))))))))
(DTypeSig false "refuseForeign" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "refuseForeign" ((PVar "decls")) (EMatch (EApp (EApp (EVar "filterMap") (EVar "foreignName")) (EVar "decls")) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "names") () (EApp (EVar "Err") (EApp (EApp (EVar "map") (EVar "foreignRefusal")) (EVar "names"))))))
(DTypeSig false "foreignName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "foreignName" ((PCon "DExtern" (PVar "d"))) (EApp (EVar "Some") (EFieldAccess (EVar "d") "edName")))
(DFunDef false "foreignName" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "foreignName") (EVar "inner")))
(DFunDef false "foreignName" (PWild) (EVar "None"))
(DTypeSig false "foreignRefusal" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "foreignRefusal" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a foreign function, and the REPL calls no C or JavaScript; declare it in a file and build the program that uses it with `medaka build`"))))
(DTypeSig false "declaredValueLine" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "PubScheme")) (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "declaredValueLine" ((PVar "host") (PVar "next") (PVar "methods") (PTuple (PVar "name") (PVar "scheme"))) (EIf (EApp (EApp (EVar "elem") (EVar "name")) (EVar "methods")) (EMatch (EApp (EVar "expressionOf") (EVar "name")) (arm (PCon "Ok" (PTuple (PVar "site") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "typeOf") (EVar "host")) (EVar "next")) (EVar "name")) (EVar "site")) (EVar "body")) (arm (PCon "Ok" (PVar "text")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (EApp (EVar "valueLine") (ETuple (EVar "name") (EVar "scheme")))))) (arm (PCon "Err" PWild) () (EApp (EVar "valueLine") (ETuple (EVar "name") (EVar "scheme"))))) (EApp (EVar "valueLine") (ETuple (EVar "name") (EVar "scheme")))))
(DTypeSig true "declare" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "declare" ((PVar "host") (PVar "state") (PVar "source") (PVar "parsed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "refuseForeign") (EVar "parsed"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveHinted") (EVar "host")) (EApp (EApp (EApp (EVar "prepareInput") (EVar "state")) (EVar "source")) (EVar "parsed")))) (ELam ((PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compiled") (EVar "host")) (EVar "state")) (EVar "input"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "typed") (PVar "built")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EApp (EVar "acceptDeclarations") (EApp (EApp (EApp (EVar "checkedAs") (EFieldAccess (EVar "typed") "current")) (EFieldAccess (EVar "typed") "evidence")) (EVar "input"))) (EFieldAccess (EVar "built") "object")) (EFieldAccess (EVar "typed") "published")))) (ELam ((PVar "accepted")) (ELet false (PVar "next") (EApp (EApp (EApp (EVar "linkedWith") (EFieldAccess (EVar "built") "instances")) (EFieldAccess (EVar "built") "identity")) (EVar "accepted")) (EApp (EVar "Ok") (ETuple (EVar "next") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "declaredValueLine") (EVar "host")) (EVar "next")) (EApp (EVar "inputMethods") (EVar "input")))) (EFieldAccess (EVar "typed") "published")) (EApp (EApp (EVar "filterMap") (EVar "declaredLine")) (EVar "parsed")))))))))))))))))
(DTypeSig true "browse" (TyFun (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "browse" ((PVar "state")) (EApp (EApp (EVar "map") (EVar "valueLine")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "it"))))) (EApp (EVar "sessionBindings") (EVar "state")))))
(DTypeSig false "printErr" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printErr" ((PVar "message")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "<repl>: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DTypeSig false "printInputError" (TyFun (TyCon "ParseError") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printInputError" ((PVar "declError") (PVar "exprError")) (EBlock (DoLet false false (PVar "declLine") (EApp (EVar "parseErrorLine") (EVar "declError"))) (DoLet false false (PVar "exprLine") (EApp (EVar "parseErrorLine") (EVar "exprError"))) (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "exprLine") (ELit (LInt 1))) (EVar "expressionOffset") (ELit (LInt 0)))) (DoLet false false (PVar "exprCol") (EBinOp "-" (EApp (EVar "parseErrorCol") (EVar "exprError")) (EVar "prefix"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">" (EVar "declLine") (EVar "exprLine")) (EBinOp "&&" (EBinOp "==" (EVar "declLine") (EVar "exprLine")) (EBinOp ">" (EApp (EVar "parseErrorCol") (EVar "declError")) (EVar "exprCol")))) (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "declError")) (EApp (EApp (EVar "printParseErr") (EVar "expressionOffset")) (EVar "exprError"))))))
(DTypeSig false "settled" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String")))) (TyEffect ("IO") None (TyCon "ReplSession")))))
(DFunDef false "settled" (PWild (PCon "Ok" (PTuple (PVar "next") (PVar "lines")))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "putStrLn")) (EVar "lines"))) (DoExpr (EVar "next"))))
(DFunDef false "settled" ((PVar "state") (PCon "Err" (PVar "errors"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "printErr")) (EVar "errors"))) (DoExpr (EVar "state"))))
(DTypeSig false "dispatchInput" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyEffect ("IO" "FileRead") None (TyCon "ReplSession"))))))
(DFunDef false "dispatchInput" ((PVar "host") (PVar "state") (PVar "source")) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "source")) (ELit (LString ""))) (EVar "state") (EMatch (EApp (EVar "expressionOf") (EVar "source")) (arm (PCon "Ok" (PTuple (PVar "site") (PVar "body"))) () (EApp (EApp (EVar "settled") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "evaluate") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")))) (arm (PCon "Err" (PVar "exprError")) () (EMatch (EApp (EVar "parseLocatedResult") (EVar "source")) (arm (PCon "Ok" (PList)) () (EVar "state")) (arm (PCon "Ok" (PVar "decls")) () (EMatch (EApp (EApp (EApp (EApp (EVar "holdingImports") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "decls")) (arm (PCon "Ok" (PTuple (PVar "held") (PVar "keyed"))) () (EApp (EApp (EVar "settled") (EVar "held")) (EApp (EApp (EApp (EApp (EVar "declare") (EVar "host")) (EVar "held")) (EVar "source")) (EVar "keyed")))) (arm (PCon "Err" (PVar "errors")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "printErr")) (EVar "errors"))) (DoExpr (EVar "state")))))) (arm (PCon "Err" (PVar "declError")) () (EBlock (DoExpr (EMatch (EVar "exprError") (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EVar "printInputError") (EVar "declError")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "declError"))))) (DoExpr (EVar "state")))))))))
(DTypeSig false "typeCommand" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "typeCommand" ((PVar "host") (PVar "state") (PVar "commandLength") (PVar "source")) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "source")) (ELit (LString ""))) (EApp (EVar "ePutStrLn") (ELit (LString ":type requires an expression"))) (EMatch (EApp (EVar "expressionOf") (EVar "source")) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EApp (EVar "printParseErr") (EBinOp "-" (EVar "expressionOffset") (EVar "commandLength"))) (EVar "e"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "ePutStrLn") (ELit (LString ":type requires an expression")))) (arm (PCon "Ok" (PTuple (PVar "site") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "typeOf") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStrLn") (EVar "text"))) (arm (PCon "Err" (PVar "errors")) () (EApp (EApp (EVar "each") (EVar "printErr")) (EVar "errors"))))))))
(DTypeSig false "browseCommand" (TyFun (TyCon "ReplSession") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "browseCommand" ((PVar "state")) (EMatch (EApp (EVar "browse") (EVar "state")) (arm (PList) () (EApp (EVar "putStrLn") (ELit (LString "(no user-defined bindings)")))) (arm (PVar "lines") () (EApp (EApp (EVar "each") (EVar "putStrLn")) (EVar "lines")))))
(DTypeSig false "resetCommand" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyEffect ("IO") None (TyCon "ReplSession")))))
(DFunDef false "resetCommand" ((PVar "host") (PVar "state")) (EMatch (EApp (EVar "newSession") (EVar "host")) (arm (PCon "Ok" (PVar "fresh")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "Session reset")))) (DoExpr (EVar "fresh")))) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EVar "printErr") (EVar "reason"))) (DoExpr (EVar "state"))))))
(DTypeSig false "runCommand" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ReplSession")))))))
(DFunDef false "runCommand" ((PVar "host") (PVar "state") (PVar "command")) (EIf (EBinOp "||" (EBinOp "==" (EVar "command") (ELit (LString ":quit"))) (EBinOp "==" (EVar "command") (ELit (LString ":q")))) (EVar "None") (EIf (EBinOp "==" (EVar "command") (ELit (LString ":reset"))) (EApp (EVar "Some") (EApp (EApp (EVar "resetCommand") (EVar "host")) (EVar "state"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "command") (ELit (LString ":browse"))) (EBinOp "==" (EVar "command") (ELit (LString ":env")))) (EBlock (DoExpr (EApp (EVar "browseCommand") (EVar "state"))) (DoExpr (EApp (EVar "Some") (EVar "state")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":type"))) (EVar "command")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "typeCommand") (EVar "host")) (EVar "state")) (ELit (LInt 5))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (EApp (EVar "stringLength") (EVar "command"))) (EVar "command")))) (DoExpr (EApp (EVar "Some") (EVar "state")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":t "))) (EVar "command")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "typeCommand") (EVar "host")) (EVar "state")) (ELit (LInt 3))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EApp (EVar "stringLength") (EVar "command"))) (EVar "command")))) (DoExpr (EApp (EVar "Some") (EVar "state")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Unknown command: ")) (EApp (EVar "$core.display") (EVar "command"))) (ELit (LString " (try :browse, :type, :reset, :quit)"))))) (DoExpr (EApp (EVar "Some") (EVar "state"))))))))))
(DTypeSig true "sessionLoop" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyEffect ("IO" "FileRead") None (TyCon "Unit")))))
(DFunDef false "sessionLoop" ((PVar "host") (PVar "state")) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka repl (:quit to exit, :reset to clear session)")))) (DoExpr (EApp (EApp (EApp (EVar "prompt") (EVar "host")) (EVar "state")) (ELit (LString ""))))))
(DTypeSig false "prompt" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyEffect ("IO" "FileRead") None (TyCon "Unit"))))))
(DFunDef false "prompt" ((PVar "host") (PVar "state") (PVar "pending")) (EBlock (DoExpr (EApp (EVar "putStr") (EIf (EBinOp "==" (EVar "pending") (ELit (LString ""))) (ELit (LString "> ")) (ELit (LString "  "))))) (DoExpr (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PVar "command") (EApp (EVar "trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "pending") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString ":"))) (EVar "command"))) (EMatch (EApp (EApp (EApp (EVar "runCommand") (EVar "host")) (EVar "state")) (EVar "command")) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EVar "prompt") (EVar "host")) (EVar "next")) (ELit (LString "")))) (arm (PCon "None") () (ELit LUnit))) (EBlock (DoLet false false (PVar "source") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pending"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "\n")))) (DoExpr (EIf (EApp (EVar "needsMore") (EVar "source")) (EApp (EApp (EApp (EVar "prompt") (EVar "host")) (EVar "state")) (EVar "source")) (EApp (EApp (EApp (EVar "prompt") (EVar "host")) (EApp (EApp (EApp (EVar "dispatchInput") (EVar "host")) (EVar "state")) (EVar "source"))) (ELit (LString ""))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false) (mem "ExternDecl" true) (mem "Loc" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false) (mem "preludeGeneration" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseLocatedResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" true) (mem "keyedWalk" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "ownClasses" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "preludeDriveInputs" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrors" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "resDiagText" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "tcDiagText" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true) (mem "packageSourceDigests" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "EntryTrust" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedRows" false))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "VmCompileInput" false) (mem "SessionObject" true) (mem "compileSessionObject" false) (mem "vmLinkVerdict" false))))
(DUse false (UseGroup ("tools" "repl_compile") ((mem "TypedInput" true) (mem "checkInput" false))))
(DUse false (UseGroup ("tools" "repl_session") ((mem "ReplSession" false) (mem "ReplInput" false) (mem "openSession" false) (mem "prepareInput" false) (mem "prepareExpression" false) (mem "prepareQuery" false) (mem "acceptDeclarations" false) (mem "acceptExpression" false) (mem "runExpression" false) (mem "resultOnly" false) (mem "sessionRows" false) (mem "expressionScheme" false) (mem "sessionBindings" false) (mem "sessionTypeIdentity" false) (mem "linkedWith" false) (mem "checkedAs" false) (mem "prepareModule" false) (mem "acceptModule" false) (mem "holdsModule" false) (mem "inputMethods" false) (mem "LibraryModule" true) (mem "withLibraries" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" true) (mem "PubScheme" true) (mem "TcReport" true) (mem "ppPubScheme" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "hasUseDecls" false))))
(DUse false (UseGroup ("tools" "repl") ((mem "importRoots" false) (mem "importedModules" false) (mem "needsMore" false) (mem "printParseErr" false) (mem "replResultScheme" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "unique" false) (mem "span" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false) (mem "startsWith" false) (mem "toChars" false) (mem "fromChars" false))))
(DUse false (UseGroup ("char") ((mem "isLowerAscii" false) (mem "isAlphaNumAscii" false))))
(DData Public "ReplHost" () ((variant "ReplHost" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "settings" (TyCon "DriveInputs")) (field "compile" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "Option") (TyCon "PackageIdentity")) (TyFun (TyCon "VmCompileInput") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "SessionObject")))))) (field "libraries" (TyFun (TyCon "String") (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "LibraryModule")) (TyApp (TyCon "List") (TyCon "Decl"))))))) (field "exportsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))) ())
(DTypeSig false "loadLibraries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "LibraryModule")) (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadLibraries" ((PVar "stdlibDir") (PVar "roots") (PVar "parsed") (PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "importedModules") (EVar "roots")) (EVar "parsed")) (EVar "source"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "modules") (PVar "sources") (PVar "entry")) () (ELet false (PVar "library") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EApp (EVar "LibraryModule") (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "path")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "path")) (EVar "sources")))) (EFieldAccess (EVar "m") "decls")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/")))) (EFieldAccess (EVar "m") "path")))) (EApp (EVar "Ok") (ETuple (EApp (EApp (EMethodRef "map") (EVar "library")) (EVar "modules")) (EVar "entry")))))))))
(DTypeSig true "openHost" (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "EntryTrust") (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplHost")))))))
(DFunDef false "openHost" ((PVar "stdlibDir") (PVar "prelude") (PVar "trust")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLinkVerdict") (EVar "stdlibDir")) (ELam (PWild) (EApp (EApp (EVar "packageSourceDigests") (EVar "prelude")) (EListLit))))) (ELam ((PVar "link")) (ELet false (PVar "rsrc") (EFieldAccess (EVar "prelude") "pnRuntimeSrc") (ELet false (PVar "csrc") (EFieldAccess (EVar "prelude") "pnCoreSrc") (ELet false (PVar "keyed") (EApp (EApp (EApp (EVar "keyedWalk") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (EApp (EVar "desugaredPrelude") (EVar "csrc"))) (EApp (EApp (EVar "preludeGeneration") (EVar "rsrc")) (EVar "csrc"))) (EApp (EVar "Ok") (ERecordCreate "ReplHost" ((fa "walk" (ERecordUpdate (EVar "keyed") ((fa "rwAllowInternal" (EFieldAccess (EVar "trust") "etTrusted")) (fa "rwClasses" (EApp (EVar "ownClasses") (EFieldAccess (EVar "trust") "etClass")))))) (fa "settings" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "preludeDriveInputs") (EUnOp "!" (EVar "selectedProfile"))) (EVar "rsrc")) (EVar "csrc")) (EVar "False")) (EListLit)) (EListLit))) (fa "compile" (EApp (EApp (EVar "compileSessionObject") (EVar "stdlibDir")) (EVar "link"))) (fa "libraries" (EApp (EApp (EApp (EVar "loadLibraries") (EVar "stdlibDir")) (EApp (EVar "importRoots") (EVar "stdlibDir"))) (EApp (EVar "Ref") (EVar "omEmpty")))) (fa "exportsFor" (EApp (EVar "stdlibExportsReader") (EApp (EVar "importRoots") (EVar "stdlibDir")))))))))))))
(DTypeSig true "newSession" (TyFun (TyCon "ReplHost") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))
(DFunDef false "newSession" ((PVar "host")) (EApp (EApp (EVar "openSession") (EFieldAccess (EVar "host") "walk")) (EListLit)))
(DTypeSig false "expressionPrefix" (TyCon "String"))
(DFunDef false "expressionPrefix" () (ELit (LString "main = ")))
(DTypeSig false "expressionOffset" (TyCon "Int"))
(DFunDef false "expressionOffset" () (EApp (EVar "stringLength") (EVar "expressionPrefix")))
(DTypeSig false "expressionOf" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "ParseError"))) (TyTuple (TyCon "Loc") (TyCon "Expr")))))
(DFunDef false "expressionOf" ((PVar "source")) (EMatch (EApp (EVar "parseLocatedResult") (EBinOp "++" (EVar "expressionPrefix") (EVar "source"))) (arm (PCon "Ok" (PList (PCon "DFunDef" PWild (PLit (LString "main")) (PList) (PVar "body") (PVar "site") PWild))) () (EApp (EVar "Ok") (ETuple (EVar "site") (EVar "body")))) (arm (PCon "Ok" PWild) () (EApp (EVar "Err") (EVar "None"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Some") (EVar "e"))))))
(DTypeSig false "reportLines" (TyFun (TyCon "TcReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reportLines" ((PVar "report")) (EApp (EVar "unique") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PRec "ModDiags" ((rf "errors" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "tcDiagText")) (EVar "errors")))) (EFieldAccess (EVar "report") "trDiagnostics")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EVar "tcDiagText") (EApp (EVar "snd") (EVar "e"))))) (EFieldAccess (EVar "report") "trResidual")))))
(DTypeSig false "resolveLines" (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyVar "a"))))
(DFunDef false "resolveLines" ((PVar "result")) (EApp (EApp (EVar "mapErr") (EApp (EMethodRef "map") (EVar "resDiagText"))) (EVar "result")))
(DTypeSig false "resolveHinted" (TyFun (TyCon "ReplHost") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyVar "a")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyVar "a"))))))
(DFunDef false "resolveHinted" ((PVar "host") (PCon "Err" (PVar "errs"))) (EApp (EVar "Err") (EApp (EApp (EMethodRef "map") (EVar "resDiagText")) (EApp (EApp (EVar "hintResErrors") (EFieldAccess (EVar "host") "exportsFor")) (EVar "errs")))))
(DFunDef false "resolveHinted" (PWild (PCon "Ok" (PVar "a"))) (EApp (EVar "Ok") (EVar "a")))
(DTypeSig false "oneLine" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyVar "a"))))
(DFunDef false "oneLine" ((PVar "result")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EListLit (EVar "reason")))) (EVar "result")))
(DTypeSig false "compiled" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "ReplInput") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "TypedInput") (TyCon "SessionObject")))))))
(DFunDef false "compiled" ((PVar "host") (PVar "state") (PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "reportLines")) (EApp (EApp (EVar "checkInput") (EFieldAccess (EVar "host") "settings")) (EVar "input")))) (ELam ((PVar "typed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EApp (EFieldAccess (EVar "host") "compile") (EApp (EVar "sessionRows") (EVar "state"))) (EApp (EVar "sessionTypeIdentity") (EVar "state"))) (EFieldAccess (EVar "typed") "code")))) (ELam ((PVar "built")) (EApp (EVar "Ok") (ETuple (EVar "typed") (EVar "built"))))))))
(DTypeSig false "stringKind" (TyCon "Int"))
(DFunDef false "stringKind" () (ELit (LInt 10)))
(DTypeSig false "rendering" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplInput") (TyCon "SessionObject")))))))
(DFunDef false "rendering" ((PVar "host") (PVar "scope") (PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam (PWild) (EListLit (ELit (LString "the result rendering does not parse"))))) (EApp (EVar "expressionOf") (EVar "source")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "site") (PVar "body")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "resolveLines") (EApp (EApp (EApp (EApp (EVar "prepareExpression") (EVar "scope")) (EVar "source")) (EVar "site")) (EVar "body")))) (ELam ((PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compiled") (EVar "host")) (EVar "scope")) (EVar "input"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "built")) () (EApp (EVar "Ok") (ETuple (EVar "input") (EVar "built"))))))))))))))
(DTypeSig false "shown" (TyFun (TyTuple (TyCon "ReplInput") (TyCon "SessionObject")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "shown" ((PTuple (PVar "input") (PVar "built"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EVar "runExpression") (EVar "input")) (EFieldAccess (EVar "built") "object")))) (ELam ((PVar "value")) (EApp (EVar "oneLine") (EApp (EApp (EVar "vmValueScalar") (EVar "value")) (EVar "stringKind"))))))
(DTypeSig false "rendered" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))))))
(DFunDef false "rendered" ((PVar "host") (PVar "scope") (PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rendering") (EVar "host")) (EVar "scope")) (EVar "source"))) (ELam ((PVar "prepared")) (EApp (EVar "shown") (EVar "prepared")))))
(DTypeSig false "wordChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "wordChar" ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DTypeSig false "plainTypeChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "plainTypeChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "wordChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "c") (ELit (LChar "(")))) (EBinOp "==" (EVar "c") (ELit (LChar ")")))) (EBinOp "==" (EVar "c") (ELit (LChar ",")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))
(DTypeSig false "groundedWords" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "groundedWords" ((PList)) (EListLit))
(DFunDef false "groundedWords" ((PCons (PVar "c") (PVar "rest"))) (EIf (EApp (EVar "wordChar") (EVar "c")) (EBlock (DoLet false false (PTuple (PVar "word") (PVar "after")) (EApp (EApp (EVar "span") (EVar "wordChar")) (EBinOp "::" (EVar "c") (EVar "rest")))) (DoExpr (EBinOp "::" (EIf (EApp (EVar "isLowerAscii") (EVar "c")) (ELit (LString "Unit")) (EApp (EVar "fromChars") (EVar "word"))) (EApp (EVar "groundedWords") (EVar "after"))))) (EBinOp "::" (EApp (EVar "fromChars") (EListLit (EVar "c"))) (EApp (EVar "groundedWords") (EVar "rest")))))
(DTypeSig false "groundedType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "groundedType" ((PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EMethodRef "toList") (EApp (EVar "toChars") (EVar "text")))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EVar "plainTypeChar")) (EVar "chars")) (EApp (EVar "Some") (EApp (EVar "stringConcat") (EApp (EVar "groundedWords") (EVar "chars")))) (EVar "None")))))
(DTypeSig false "renderingAtAnyType" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplInput") (TyCon "SessionObject"))))))))
(DFunDef false "renderingAtAnyType" ((PVar "host") (PVar "state") (PVar "source") (PVar "text")) (EMatch (EApp (EApp (EApp (EVar "rendering") (EVar "host")) (EVar "state")) (EBinOp "++" (EBinOp "++" (ELit (LString "debug (")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString ")")))) (arm (PCon "Ok" (PVar "prepared")) () (EApp (EVar "Ok") (EVar "prepared"))) (arm (PCon "Err" (PVar "unrendered")) () (EMatch (EApp (EVar "groundedType") (EVar "text")) (arm (PCon "Some" (PVar "grounded")) () (EApp (EApp (EApp (EVar "rendering") (EVar "host")) (EVar "state")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "debug ((")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString ") : "))) (EApp (EVar "$core.display") (EVar "grounded"))) (ELit (LString ")"))))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "unrendered")))))))
(DTypeSig false "isFunction" (TyFun (TyCon "PubScheme") (TyCon "Bool")))
(DFunDef false "isFunction" ((PVar "published")) (EMatch (EFieldAccess (EVar "published") "psScheme") (arm (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t")) () (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DTypeSig false "resultLine" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "resultLine" ((PLit (LString "Unit")) PWild) (EListLit))
(DFunDef false "resultLine" ((PVar "scheme") (PCon "Ok" (PVar "text"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "scheme"))) (ELit (LString "")))))
(DFunDef false "resultLine" ((PVar "scheme") (PCon "Err" PWild)) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "_ : ")) (EApp (EVar "$core.display") (EVar "scheme"))) (ELit (LString "")))))
(DTypeSig false "unsavedScheme" (TyFun (TyCon "TypedInput") (TyApp (TyCon "Option") (TyCon "PubScheme"))))
(DFunDef false "unsavedScheme" ((PVar "typed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (ELit (LString "$replValue"))) (EFieldAccess (EVar "typed") "published"))) (ELam ((PVar "wrapper")) (EApp (EVar "replResultScheme") (EVar "wrapper")))))
(DTypeSig false "schemeText" (TyFun (TyApp (TyCon "Option") (TyCon "PubScheme")) (TyCon "String")))
(DFunDef false "schemeText" ((PCon "Some" (PVar "scheme"))) (EApp (EVar "ppPubScheme") (EVar "scheme")))
(DFunDef false "schemeText" ((PCon "None")) (ELit (LString "?")))
(DTypeSig false "unsaved" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "ReplInput") (TyFun (TyCon "TypedInput") (TyFun (TyCon "SessionObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "unsaved" ((PVar "host") (PVar "state") (PVar "source") (PVar "input") (PVar "typed") (PVar "built")) (EBlock (DoLet false false (PVar "scheme") (EApp (EVar "unsavedScheme") (EVar "typed"))) (DoLet false false (PVar "text") (EApp (EVar "schemeText") (EVar "scheme"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "isFunction")) (EVar "scheme")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EVar "runExpression") (EVar "input")) (EFieldAccess (EVar "built") "object")))) (ELam (PWild) (EApp (EVar "Ok") (ETuple (EVar "state") (EApp (EApp (EVar "resultLine") (EVar "text")) (EApp (EVar "Ok") (ELit (LString "<closure>")))))))) (EMatch (EApp (EApp (EApp (EApp (EVar "renderingAtAnyType") (EVar "host")) (EVar "state")) (EApp (EVar "trimAscii") (EVar "source"))) (EVar "text")) (arm (PCon "Ok" (PVar "prepared")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "shown") (EVar "prepared"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ETuple (EVar "state") (EApp (EApp (EVar "resultLine") (EVar "text")) (EApp (EVar "Ok") (EVar "value")))))))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EVar "runExpression") (EVar "input")) (EFieldAccess (EVar "built") "object")))) (ELam (PWild) (EApp (EVar "Ok") (ETuple (EVar "state") (EApp (EApp (EVar "resultLine") (EVar "text")) (EApp (EVar "Err") (EListLit)))))))))))))
(DTypeSig false "generalScheme" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "PubScheme"))))))))))
(DFunDef false "generalScheme" ((PVar "host") (PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveHinted") (EVar "host")) (EApp (EApp (EApp (EApp (EVar "prepareQuery") (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")))) (ELam ((PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "reportLines")) (EApp (EApp (EVar "checkInput") (EFieldAccess (EVar "host") "settings")) (EVar "input")))) (ELam ((PVar "typed")) (EApp (EVar "Ok") (EApp (EVar "unsavedScheme") (EVar "typed"))))))))
(DTypeSig false "unapplied" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "unapplied" ((PVar "host") (PVar "state") (PVar "source") (PVar "site") (PVar "body") (PVar "failure")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "generalScheme") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")) (arm (PCon "Ok" (PCon "Some" (PVar "scheme"))) () (EIf (EApp (EVar "isFunction") (EVar "scheme")) (EApp (EVar "Ok") (ETuple (EVar "state") (EApp (EApp (EVar "resultLine") (EApp (EVar "ppPubScheme") (EVar "scheme"))) (EApp (EVar "Ok") (ELit (LString "<closure>")))))) (EApp (EVar "Err") (EVar "failure")))) (arm PWild () (EApp (EVar "Err") (EVar "failure")))))
(DTypeSig true "evaluate" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "evaluate" ((PVar "host") (PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveHinted") (EVar "host")) (EApp (EApp (EApp (EApp (EVar "prepareExpression") (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")))) (ELam ((PVar "input")) (EMatch (EApp (EApp (EApp (EVar "compiled") (EVar "host")) (EVar "state")) (EVar "input")) (arm (PCon "Err" (PVar "failure")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unapplied") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")) (EVar "failure"))) (arm (PCon "Ok" (PTuple (PVar "typed") (PVar "built"))) () (EMatch (EApp (EApp (EVar "expressionScheme") (EVar "input")) (EFieldAccess (EVar "typed") "checked")) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unsaved") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "input")) (EVar "typed")) (EVar "built"))) (arm (PCon "Ok" (PVar "scheme")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EApp (EVar "acceptExpression") (EVar "input")) (EFieldAccess (EVar "built") "object")) (EFieldAccess (EVar "typed") "checked")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "next") PWild) () (EIf (EApp (EVar "isFunction") (EVar "scheme")) (EBlock (DoLet false false (PVar "general") (EApp (EApp (EVar "optionOr") (EVar "scheme")) (EApp (EVar "unsavedScheme") (EVar "typed")))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "next") (EApp (EApp (EVar "resultLine") (EApp (EVar "ppPubScheme") (EVar "general"))) (EApp (EVar "Ok") (ELit (LString "<closure>")))))))) (EApp (EVar "Ok") (ETuple (EVar "next") (EApp (EApp (EVar "resultLine") (EApp (EVar "ppPubScheme") (EVar "scheme"))) (EApp (EApp (EApp (EVar "rendered") (EVar "host")) (EApp (EVar "resultOnly") (EVar "next"))) (ELit (LString "debug it"))))))))))))))))))
(DTypeSig true "typeOf" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))))))))
(DFunDef false "typeOf" ((PVar "host") (PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EApp (EApp (EMethodRef "map") (EVar "schemeText")) (EApp (EApp (EApp (EApp (EApp (EVar "generalScheme") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body"))))
(DTypeSig false "declaredLine" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "declaredLine" ((PRec "DData" ((rf "dataName" (PVar "name"))) false)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DFunDef false "declaredLine" ((PRec "DNewtype" ((rf "newtypeName" (PVar "name"))) false)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DFunDef false "declaredLine" ((PRec "DInterface" ((rf "name" (PVar "name"))) true)) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "interface ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DFunDef false "declaredLine" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaredLine") (EVar "inner")))
(DFunDef false "declaredLine" (PWild) (EVar "None"))
(DTypeSig false "valueLine" (TyFun (TyTuple (TyCon "String") (TyCon "PubScheme")) (TyCon "String")))
(DFunDef false "valueLine" ((PTuple (PVar "name") (PVar "scheme"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EVar "scheme")))) (ELit (LString ""))))
(DTypeSig true "holdingImports" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "holdingImports" ((PVar "host") (PVar "state") (PVar "source") (PVar "parsed")) (EIf (EApp (EVar "hasUseDecls") (EVar "parsed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EFieldAccess (EVar "host") "libraries") (EVar "source")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "modules") (PVar "keyed")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "holdingModules") (EVar "host")) (EVar "state")) (EVar "modules"))) (ELam ((PVar "held")) (EApp (EVar "Ok") (ETuple (EVar "held") (EVar "keyed"))))))))) (EApp (EVar "Ok") (ETuple (EVar "state") (EVar "parsed")))))
(DTypeSig false "holdingModules" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "LibraryModule")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "ReplSession")))))))
(DFunDef false "holdingModules" (PWild (PVar "state") (PList)) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "holdingModules" ((PVar "host") (PVar "state") (PCons (PVar "m") (PVar "rest"))) (EIf (EFieldAccess (EVar "m") "libraryLinked") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "resolveLines") (EApp (EApp (EVar "withLibraries") (EListLit (EVar "m"))) (EVar "state")))) (ELam ((PVar "next")) (EApp (EApp (EApp (EVar "holdingModules") (EVar "host")) (EVar "next")) (EVar "rest")))) (EIf (EApp (EApp (EVar "holdsModule") (EFieldAccess (EVar "m") "libraryId")) (EVar "state")) (EApp (EApp (EApp (EVar "holdingModules") (EVar "host")) (EVar "state")) (EVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EMethodRef "map") (ELam ((PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "libraryPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "holdingSource") (EVar "host")) (EVar "state")) (EVar "m")))) (ELam ((PVar "next")) (EApp (EApp (EApp (EVar "holdingModules") (EVar "host")) (EVar "next")) (EVar "rest")))))))
(DTypeSig false "holdingSource" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "LibraryModule") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "ReplSession")))))))
(DFunDef false "holdingSource" ((PVar "host") (PVar "state") (PVar "m")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "refuseForeign") (EFieldAccess (EVar "m") "libraryDecls"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveHinted") (EVar "host")) (EApp (EApp (EVar "prepareModule") (EVar "state")) (EVar "m")))) (ELam ((PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compiled") (EVar "host")) (EVar "state")) (EVar "input"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "typed") (PVar "built")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EApp (EVar "acceptModule") (EApp (EApp (EApp (EVar "checkedAs") (EFieldAccess (EVar "typed") "current")) (EFieldAccess (EVar "typed") "evidence")) (EVar "input"))) (EFieldAccess (EVar "built") "object")) (EFieldAccess (EVar "typed") "published")))) (ELam ((PVar "accepted")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "linkedWith") (EFieldAccess (EVar "built") "instances")) (EFieldAccess (EVar "built") "identity")) (EVar "accepted"))))))))))))))
(DTypeSig false "refuseForeign" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "refuseForeign" ((PVar "decls")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "foreignName")) (EVar "decls")) (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "names") () (EApp (EVar "Err") (EApp (EApp (EMethodRef "map") (EVar "foreignRefusal")) (EVar "names"))))))
(DTypeSig false "foreignName" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "foreignName" ((PCon "DExtern" (PVar "d"))) (EApp (EVar "Some") (EFieldAccess (EVar "d") "edName")))
(DFunDef false "foreignName" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "foreignName") (EVar "inner")))
(DFunDef false "foreignName" (PWild) (EVar "None"))
(DTypeSig false "foreignRefusal" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "foreignRefusal" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a foreign function, and the REPL calls no C or JavaScript; declare it in a file and build the program that uses it with `medaka build`"))))
(DTypeSig false "declaredValueLine" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "PubScheme")) (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "declaredValueLine" ((PVar "host") (PVar "next") (PVar "methods") (PTuple (PVar "name") (PVar "scheme"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "methods")) (EMatch (EApp (EVar "expressionOf") (EVar "name")) (arm (PCon "Ok" (PTuple (PVar "site") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "typeOf") (EVar "host")) (EVar "next")) (EVar "name")) (EVar "site")) (EVar "body")) (arm (PCon "Ok" (PVar "text")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (EApp (EVar "valueLine") (ETuple (EVar "name") (EVar "scheme")))))) (arm (PCon "Err" PWild) () (EApp (EVar "valueLine") (ETuple (EVar "name") (EVar "scheme"))))) (EApp (EVar "valueLine") (ETuple (EVar "name") (EVar "scheme")))))
(DTypeSig true "declare" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "declare" ((PVar "host") (PVar "state") (PVar "source") (PVar "parsed")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "refuseForeign") (EVar "parsed"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveHinted") (EVar "host")) (EApp (EApp (EApp (EVar "prepareInput") (EVar "state")) (EVar "source")) (EVar "parsed")))) (ELam ((PVar "input")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "compiled") (EVar "host")) (EVar "state")) (EVar "input"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "typed") (PVar "built")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "oneLine") (EApp (EApp (EApp (EVar "acceptDeclarations") (EApp (EApp (EApp (EVar "checkedAs") (EFieldAccess (EVar "typed") "current")) (EFieldAccess (EVar "typed") "evidence")) (EVar "input"))) (EFieldAccess (EVar "built") "object")) (EFieldAccess (EVar "typed") "published")))) (ELam ((PVar "accepted")) (ELet false (PVar "next") (EApp (EApp (EApp (EVar "linkedWith") (EFieldAccess (EVar "built") "instances")) (EFieldAccess (EVar "built") "identity")) (EVar "accepted")) (EApp (EVar "Ok") (ETuple (EVar "next") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "declaredValueLine") (EVar "host")) (EVar "next")) (EApp (EVar "inputMethods") (EVar "input")))) (EFieldAccess (EVar "typed") "published")) (EApp (EApp (EMethodRef "filterMap") (EVar "declaredLine")) (EVar "parsed")))))))))))))))))
(DTypeSig true "browse" (TyFun (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "browse" ((PVar "state")) (EApp (EApp (EMethodRef "map") (EVar "valueLine")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "it"))))) (EApp (EVar "sessionBindings") (EVar "state")))))
(DTypeSig false "printErr" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printErr" ((PVar "message")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "<repl>: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))
(DTypeSig false "printInputError" (TyFun (TyCon "ParseError") (TyFun (TyCon "ParseError") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "printInputError" ((PVar "declError") (PVar "exprError")) (EBlock (DoLet false false (PVar "declLine") (EApp (EVar "parseErrorLine") (EVar "declError"))) (DoLet false false (PVar "exprLine") (EApp (EVar "parseErrorLine") (EVar "exprError"))) (DoLet false false (PVar "prefix") (EIf (EBinOp "==" (EVar "exprLine") (ELit (LInt 1))) (EVar "expressionOffset") (ELit (LInt 0)))) (DoLet false false (PVar "exprCol") (EBinOp "-" (EApp (EVar "parseErrorCol") (EVar "exprError")) (EVar "prefix"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">" (EVar "declLine") (EVar "exprLine")) (EBinOp "&&" (EBinOp "==" (EVar "declLine") (EVar "exprLine")) (EBinOp ">" (EApp (EVar "parseErrorCol") (EVar "declError")) (EVar "exprCol")))) (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "declError")) (EApp (EApp (EVar "printParseErr") (EVar "expressionOffset")) (EVar "exprError"))))))
(DTypeSig false "settled" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "ReplSession") (TyApp (TyCon "List") (TyCon "String")))) (TyEffect ("IO") None (TyCon "ReplSession")))))
(DFunDef false "settled" (PWild (PCon "Ok" (PTuple (PVar "next") (PVar "lines")))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "putStrLn")) (EVar "lines"))) (DoExpr (EVar "next"))))
(DFunDef false "settled" ((PVar "state") (PCon "Err" (PVar "errors"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "printErr")) (EVar "errors"))) (DoExpr (EVar "state"))))
(DTypeSig false "dispatchInput" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyEffect ("IO" "FileRead") None (TyCon "ReplSession"))))))
(DFunDef false "dispatchInput" ((PVar "host") (PVar "state") (PVar "source")) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "source")) (ELit (LString ""))) (EVar "state") (EMatch (EApp (EVar "expressionOf") (EVar "source")) (arm (PCon "Ok" (PTuple (PVar "site") (PVar "body"))) () (EApp (EApp (EVar "settled") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "evaluate") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")))) (arm (PCon "Err" (PVar "exprError")) () (EMatch (EApp (EVar "parseLocatedResult") (EVar "source")) (arm (PCon "Ok" (PList)) () (EVar "state")) (arm (PCon "Ok" (PVar "decls")) () (EMatch (EApp (EApp (EApp (EApp (EVar "holdingImports") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "decls")) (arm (PCon "Ok" (PTuple (PVar "held") (PVar "keyed"))) () (EApp (EApp (EVar "settled") (EVar "held")) (EApp (EApp (EApp (EApp (EVar "declare") (EVar "host")) (EVar "held")) (EVar "source")) (EVar "keyed")))) (arm (PCon "Err" (PVar "errors")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "printErr")) (EVar "errors"))) (DoExpr (EVar "state")))))) (arm (PCon "Err" (PVar "declError")) () (EBlock (DoExpr (EMatch (EVar "exprError") (arm (PCon "Some" (PVar "e")) () (EApp (EApp (EVar "printInputError") (EVar "declError")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "printParseErr") (ELit (LInt 0))) (EVar "declError"))))) (DoExpr (EVar "state")))))))))
(DTypeSig false "typeCommand" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "typeCommand" ((PVar "host") (PVar "state") (PVar "commandLength") (PVar "source")) (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "source")) (ELit (LString ""))) (EApp (EVar "ePutStrLn") (ELit (LString ":type requires an expression"))) (EMatch (EApp (EVar "expressionOf") (EVar "source")) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EApp (EVar "printParseErr") (EBinOp "-" (EVar "expressionOffset") (EVar "commandLength"))) (EVar "e"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "ePutStrLn") (ELit (LString ":type requires an expression")))) (arm (PCon "Ok" (PTuple (PVar "site") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "typeOf") (EVar "host")) (EVar "state")) (EVar "source")) (EVar "site")) (EVar "body")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "putStrLn") (EVar "text"))) (arm (PCon "Err" (PVar "errors")) () (EApp (EApp (EDictApp "each") (EVar "printErr")) (EVar "errors"))))))))
(DTypeSig false "browseCommand" (TyFun (TyCon "ReplSession") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "browseCommand" ((PVar "state")) (EMatch (EApp (EVar "browse") (EVar "state")) (arm (PList) () (EApp (EVar "putStrLn") (ELit (LString "(no user-defined bindings)")))) (arm (PVar "lines") () (EApp (EApp (EDictApp "each") (EVar "putStrLn")) (EVar "lines")))))
(DTypeSig false "resetCommand" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyEffect ("IO") None (TyCon "ReplSession")))))
(DFunDef false "resetCommand" ((PVar "host") (PVar "state")) (EMatch (EApp (EVar "newSession") (EVar "host")) (arm (PCon "Ok" (PVar "fresh")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "Session reset")))) (DoExpr (EVar "fresh")))) (arm (PCon "Err" (PVar "reason")) () (EBlock (DoExpr (EApp (EVar "printErr") (EVar "reason"))) (DoExpr (EVar "state"))))))
(DTypeSig false "runCommand" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ReplSession")))))))
(DFunDef false "runCommand" ((PVar "host") (PVar "state") (PVar "command")) (EIf (EBinOp "||" (EBinOp "==" (EVar "command") (ELit (LString ":quit"))) (EBinOp "==" (EVar "command") (ELit (LString ":q")))) (EVar "None") (EIf (EBinOp "==" (EVar "command") (ELit (LString ":reset"))) (EApp (EVar "Some") (EApp (EApp (EVar "resetCommand") (EVar "host")) (EVar "state"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "command") (ELit (LString ":browse"))) (EBinOp "==" (EVar "command") (ELit (LString ":env")))) (EBlock (DoExpr (EApp (EVar "browseCommand") (EVar "state"))) (DoExpr (EApp (EVar "Some") (EVar "state")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":type"))) (EVar "command")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "typeCommand") (EVar "host")) (EVar "state")) (ELit (LInt 5))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (EApp (EVar "stringLength") (EVar "command"))) (EVar "command")))) (DoExpr (EApp (EVar "Some") (EVar "state")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":t "))) (EVar "command")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "typeCommand") (EVar "host")) (EVar "state")) (ELit (LInt 3))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (EApp (EVar "stringLength") (EVar "command"))) (EVar "command")))) (DoExpr (EApp (EVar "Some") (EVar "state")))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "Unknown command: ")) (EApp (EVar "$core.display") (EVar "command"))) (ELit (LString " (try :browse, :type, :reset, :quit)"))))) (DoExpr (EApp (EVar "Some") (EVar "state"))))))))))
(DTypeSig true "sessionLoop" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyEffect ("IO" "FileRead") None (TyCon "Unit")))))
(DFunDef false "sessionLoop" ((PVar "host") (PVar "state")) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka repl (:quit to exit, :reset to clear session)")))) (DoExpr (EApp (EApp (EApp (EVar "prompt") (EVar "host")) (EVar "state")) (ELit (LString ""))))))
(DTypeSig false "prompt" (TyFun (TyCon "ReplHost") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyEffect ("IO" "FileRead") None (TyCon "Unit"))))))
(DFunDef false "prompt" ((PVar "host") (PVar "state") (PVar "pending")) (EBlock (DoExpr (EApp (EVar "putStr") (EIf (EBinOp "==" (EVar "pending") (ELit (LString ""))) (ELit (LString "> ")) (ELit (LString "  "))))) (DoExpr (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "line")) () (EBlock (DoLet false false (PVar "command") (EApp (EVar "trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "pending") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString ":"))) (EVar "command"))) (EMatch (EApp (EApp (EApp (EVar "runCommand") (EVar "host")) (EVar "state")) (EVar "command")) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EVar "prompt") (EVar "host")) (EVar "next")) (ELit (LString "")))) (arm (PCon "None") () (ELit LUnit))) (EBlock (DoLet false false (PVar "source") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pending"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "\n")))) (DoExpr (EIf (EApp (EVar "needsMore") (EVar "source")) (EApp (EApp (EApp (EVar "prompt") (EVar "host")) (EVar "state")) (EVar "source")) (EApp (EApp (EApp (EVar "prompt") (EVar "host")) (EApp (EApp (EApp (EVar "dispatchInput") (EVar "host")) (EVar "state")) (EVar "source"))) (ELit (LString ""))))))))))))))
