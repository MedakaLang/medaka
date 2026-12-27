# META
source_lines=898
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{
  EvEntry(..), EvId(..), EvTable, Decl(..), Expr(..), Lit(..), Pat(..), Loc,
  UsePath(..), UseMember(..), DataVis(..), Variant(..), ConPayload(..),
  IfaceMethod(..), noDeclLoc, noBinderId, variantName
}
import frontend.desugar.{desugarIn}
import frontend.import_qualifier.{importedModule, qualifierImport}
import frontend.resolve.{
  ResolveWalk(..), ResError, ResolvedModule, ResolvedProgram, assembleResolved,
  resolveModuleIn, resolvedModuleErrors, resolvedExports, stampDeclOrigins
}
import frontend.visibility.{ModuleExports, singleImportName}
import types.module_interface.{freshModuleSerial, moduleSourceKey}
import string.{startsWith}
import frontend.name_scope.{declaredValueSets}
import backend.bc_object.{
  BytecodeObject, FunctionCode, Reference(..), encodeObject
}
import bytes as B
import array as A
import list.{indexed, reverse}
import ir.core_ir.{LinkedBinding(..), LinkedInstance, LinkedRows, linkedRowsOf}
import backend.package_identity.{PackageIdentity}
import support.util.{joinDot}
import support.ordmap.{
  OrdMap, omDelete, omEmpty, omFromNames, omHasKey, omInsert, omLookup
}
import types.private_mangle.{mangledName}
import types.publish.{
  PubScheme(..), CheckedProgram, CompletedMains, emptyCompletedMains,
  saveMainType, liveCells
}
import types.serve_policy.{StepKeys(..)}
import map as M

data Binding = Binding {
  owner : String,
  symbol : String,
  declaredAs : String,
  scheme : PubScheme,
  savedValue : VmValue,
}

-- A type, interface or effect an input declared: the input's module, the
-- member a later input imports it by, and the constructors it brings.
data Declared = Declared {
  declaredIn : String,
  declaredMember : UseMember,
  declaredCtors : List String,
}

-- A module an input imports: its id, its file, that file's text and its
-- parsed declarations. [libraryLinked] says it is a module of the standard
-- library this binary links, whose package rows answer for its code; any
-- other module is compiled from its source (`prepareModule`).
public export data LibraryModule = LibraryModule {
  libraryId : String,
  libraryPath : String,
  librarySource : String,
  libraryDecls : List Decl,
  libraryLinked : Bool,
}

data History = History {
  walk : ResolveWalk,
  terminal : ResolvedModule,
  known : OrdMap ModuleExports,
  past : List ResolvedModule,
  codeUnits : List (String, List Decl),
  keys : List String,
  -- What the check decided at each dispatch in the inputs that declare an
  -- interface. An impl of a later input that leaves a method to its default
  -- compiles that default's body again.
  evidence : EvTable,
}

export data ReplSession = ReplSession {
  machine : VmSession,
  symbols : OrdMap Binding,
  scope : OrdMap Binding,
  history : History,
  completed : CompletedMains,
  beforeResult : Option ReplSession,
  -- The types, interfaces and effects in scope by name, the module of each
  -- interface method in scope, and the modules whose instances every later
  -- input sees.
  sessionTypes : OrdMap Declared,
  sessionMethods : OrdMap String,
  sessionInstances : List String,
  -- What the compiled inputs give the lowering of the next one: the instances
  -- they define, and the type identities assigned so far (None before the
  -- first compiled declaration, when they are the package's own).
  linkedInstances : List LinkedInstance,
  typeIdentity : Option PackageIdentity,
  -- The library modules the session holds, and what the user's imports of
  -- them give every later input: each explicitly imported member by the name
  -- it binds, with its module's path, and each other import whole (a bare
  -- import of every imported module, so its instances stay in scope).
  sessionLibraries : List String,
  importedNames : OrdMap (List String, UseMember),
  importedModules : List Decl,
  -- The modules the session compiled from their source files
  -- (`acceptModule`).
  sourceModules : List String,
}

export
openSession : ResolveWalk -> List String -> <IO> Result String ReplSession
openSession walk args = do
  machine <- vmOpenSession args
  let end = resolveModuleIn walk None omEmpty "@repl-check" []
  Ok
    (ReplSession
      machine
      omEmpty
      omEmpty
      (History walk end omEmpty [] [] [] [])
      emptyCompletedMains
      None
      omEmpty
      omEmpty
      []
      []
      None
      []
      omEmpty
      []
      [])

export data ReplInput = ReplInput {
  prior : ReplSession,
  owner : String,
  unit : ResolvedModule,
  codeDecls : List Decl,
  source : String,
  expressionOnly : Bool,
  -- The input's module as its check elaborated it (`checkedAs`), and the evidence
  -- its dispatches are read against, where the session keeps those in place of the
  -- source declarations.
  elaborated : Option (List Decl, EvTable),
}

export
prepareInput : ReplSession ->
  String ->
  List Decl ->
  Result (List ResError) ReplInput
prepareInput state source parsed =
  let (values, _) = declaredValueSets parsed
  -- The compiler checks a host entry for every input. Loading declarations
  -- runs only their initializers, even when the user supplies a program body.
  let decls =
    if omHasKey "main" values then
      parsed
    else
      DFunDef False "main" [] (ELit LUnit) noDeclLoc noBinderId :: parsed
  prepare False state source decls

-- The program body can only run as main. The private function gives its
-- result an ordinary importable name once the VM has evaluated the input.
resultName : String
resultName = "$replValue"

export
prepareExpression : ReplSession ->
  String ->
  Loc ->
  Expr ->
  Result (List ResError) ReplInput
prepareExpression state source site body =
  let compute = DFunDef True resultName [PLit LUnit] body site noBinderId
  -- The called name alone holds the span, as in parsed source. File bounds are
  -- placed by span, so one on the call as well would have the function's bound
  -- placed on the call's result.
  let enter =
    DFunDef
      True
      "main"
      []
      (EApp (ELoc site (EVar resultName)) (ELit LUnit))
      site
      noBinderId
  prepare True state source [compute, enter]

-- The expression wrapped as `prepareExpression` wraps it, under an entry that
-- does not evaluate it: no use fixes its type, so its scheme is as general
-- as the text is.
export
prepareQuery : ReplSession ->
  String ->
  Loc ->
  Expr ->
  Result (List ResError) ReplInput
prepareQuery state source site body =
  let compute = DFunDef True resultName [PLit LUnit] body site noBinderId
  let enter = DFunDef True "main" [] (ELit LUnit) site noBinderId
  prepare True state source [compute, enter]

prepare : Bool ->
  ReplSession ->
  String ->
  List Decl ->
  Result (List ResError) ReplInput
prepare expressionOnly state source parsed =
  let h = state.history
  let owner = "@repl" ++ intToString (freshModuleSerial ())
  -- A qualified reference is rewritten by the alias import its module holds,
  -- so an earlier input's alias import is this input's own.
  let aliases = filter aliasImport state.importedModules
  let own = desugarIn owner (aliases ++ parsed)
  let local = inputDecls state own
  let m = resolveModuleIn h.walk None h.known owner local
  match resolvedModuleErrors m
    [] =>
      let surface =
        if all definesOnlyValues own then map exportValue own else local
      Ok (ReplInput state owner m surface source expressionOnly None)
    errors => Err errors

-- Compiled value definitions expose their own names. Their bodies are never
-- emitted again, and the private imports used by those bodies declare no names
-- for a later input. Other declaration forms retain their complete scope.
definesOnlyValues : Decl -> Bool
definesOnlyValues (DFunDef _ _ _ _ _ _ | DTypeSig _ _ _ _ | DLetGroup _ _) =
  True
definesOnlyValues (DAttrib _ d) = definesOnlyValues d
definesOnlyValues _ = False

export
inputCodeUnits : ReplInput -> List Decl -> List (String, List Decl)
inputCodeUnits input current =
  reverse ((input.owner, current) :: input.prior.history.codeUnits)

-- [input] kept, once accepted, as [current]: its module as the check
-- elaborated it. The check names each type an impl head or a signature
-- mentions by the module that declares it, which is how a later input's
-- lowering tells this module's `Color` from an earlier input's. An input of
-- values alone declares no type and keeps its source.
export
checkedAs : List Decl -> EvTable -> ReplInput -> ReplInput
checkedAs current evidence input =
  if all definesOnlyValues input.codeDecls then
    input
  else
    let kept =
      if isEmpty (inputMethods input) then
        []
      else
        filter (e => evidenceOwner e == input.owner) evidence
    { input | elaborated = Some (current, kept) }

-- What [input] is compiled against: [checked], the evidence of its own check, with
-- that kept of the earlier inputs whose bodies it may compile again. A check that
-- read one of those inputs again published it again; the bodies held are the kept
-- one's.
export
inputEvidence : ReplInput -> EvTable -> EvTable
inputEvidence input checked =
  let kept = input.prior.history.evidence
  let owners = omFromNames (map evidenceOwner kept) omEmpty
  kept ++ filter (e => not (omHasKey (evidenceOwner e) owners)) checked

evidenceOwner : EvEntry -> String
evidenceOwner (EvEntry (EvId m _) _) = m

appendInput : ReplInput -> History -> History
appendInput input h =
  let known = match resolvedExports input.unit
    Some exports => omInsert input.owner exports h.known
    None => h.known
  { h |
    known = known,
    past = input.unit :: h.past,
    -- A later input's lowering names a type or interface of this module by
    -- the module, as the check of this input did.

    codeUnits =
      (
          input.owner,
          stampDeclOrigins
            input.owner
            (option input.codeDecls fst input.elaborated),
        )
        :: h.codeUnits,
    keys = input.source :: h.keys,
    evidence = option [] snd input.elaborated ++ h.evidence,
  }

export
inputOwner : ReplInput -> String
inputOwner input = input.owner

-- The library modules the input is checked with.
export
inputLibraries : ReplInput -> List String
inputLibraries input = input.prior.sessionLibraries

-- The input's module and the modules of the session's earlier inputs: the
-- increments of the one module a session is.
export
inputIncrements : ReplInput -> List String
inputIncrements input =
  let state = input.prior
  input.owner
    :: filter
      (mid =>
        not (elem mid state.sessionLibraries)
          && not (elem mid state.sourceModules))
      (map fst state.history.codeUnits)

-- The modules the session compiles from source: its inputs and the source
-- modules they import.
export
inputCompiled : ReplInput -> List String
inputCompiled input = inputIncrements input ++ input.prior.sourceModules

-- Whether the session compiled the module [mid] from its source file.
export
holdsModule : String -> ReplSession -> Bool
holdsModule mid state = elem mid state.sourceModules

-- The key one compilation of the source module [m] is checked under. The
-- interface cache is the process's, and a module it serves is not elaborated,
-- so a session after `:reset` that found the first session's entry would hold
-- the module's interface and none of its code.
compilationKey : LibraryModule -> String
compilationKey m =
  moduleSourceKey
    m.libraryId
    "\{m.libraryPath}#\{intToString (freshModuleSerial ())}"
    m.librarySource

-- The session input a source module is compiled as: its declarations under
-- its own id, with the entry every input is checked under where it declares
-- none. The modules it imports are held already.
export
prepareModule : ReplSession -> LibraryModule -> Result (List ResError) ReplInput
prepareModule state m =
  let h = state.history
  let (values, _) = declaredValueSets m.libraryDecls
  let entered =
    if omHasKey "main" values then
      m.libraryDecls
    else
      DFunDef False "main" [] (ELit LUnit) noDeclLoc noBinderId
        :: m.libraryDecls
  let decls = desugarIn m.libraryId entered
  let unit = resolveModuleIn h.walk None h.known m.libraryId decls
  match resolvedModuleErrors unit
    [] =>
      Ok (ReplInput state m.libraryId unit decls (compilationKey m) False None)
    errors => Err errors

-- [state] holding each of [modules] it did not hold. They come in dependency
-- order; each is resolved against the modules before it as the library it
-- is, and is checked once per process under its file's key.
export
withLibraries : List LibraryModule ->
  ReplSession ->
  Result (List ResError) ReplSession
withLibraries [] state = Ok state
withLibraries (m :: rest) state =
  let h = state.history
  if elem m.libraryId state.sessionLibraries then
    withLibraries rest state
  else
    let decls =
      stampDeclOrigins m.libraryId (desugarIn m.libraryId m.libraryDecls)
    let trusting = { h.walk | rwAllowInternal = True }
    let unit = resolveModuleIn trusting None h.known m.libraryId decls
    match (resolvedModuleErrors unit, resolvedExports unit)
      ([], Some exports) => withLibraries rest { state |
        history = { h |
          known = omInsert m.libraryId exports h.known,
          past = unit :: h.past,
          codeUnits = (m.libraryId, decls) :: h.codeUnits,
          keys =
            moduleSourceKey m.libraryId m.libraryPath m.librarySource :: h.keys,
        },
        sessionLibraries = m.libraryId :: state.sessionLibraries,
      }
      (errors, _) => Err errors

-- The empty terminal puts this input through the ordinary dependency recording
-- step. A later input can then use its published types.
export
inputProgram : ReplInput -> ResolvedProgram
inputProgram input =
  let h = input.prior.history
  assembleResolved h.walk (reverse (h.terminal :: input.unit :: h.past))

export
inputSteps : ReplInput -> StepKeys
inputSteps input =
  -- An expression publishes its scheme only once its value exists. Its
  -- temporary check never needs an entry in the process-wide interface cache.
  let current = if input.expressionOnly then None else Some input.source
  RecordingWithValues
    (reverse (None :: current :: map Some input.prior.history.keys))
    input.prior.completed

export
bindingScheme : String -> ReplSession -> Option PubScheme
bindingScheme name state =
  map (b => (b : Binding).scheme) (omLookup name state.scope)

-- Session imports are values, including those that hold callable closures.
export
sessionRows : ReplSession -> LinkedRows
sessionRows state =
  linkedRowsOf
    (map
      (b =>
        LinkedBinding
          (b : Binding).symbol
          b.owner
          0
          (length b.scheme.psContext))
      (M.values state.symbols))
    state.linkedInstances
    []

-- The type identities a compiler plans the next input against.
export
sessionTypeIdentity : ReplSession -> Option PackageIdentity
sessionTypeIdentity state = state.typeIdentity

-- [state] once an accepted input's compilation defined [instances] and left
-- the session's type identities at [identity].
export
linkedWith : List LinkedInstance ->
  PackageIdentity ->
  ReplSession ->
  ReplSession
linkedWith instances identity state = { state |
  linkedInstances = state.linkedInstances ++ instances,
  typeIdentity = Some identity,
}

export
loadInput : ReplSession -> BytecodeObject -> <IO> Result String VmProgram
loadInput state object = do
  bytes <- mapErr display (encodeObject object)
  vmLoadInput
    state.machine
    (B.lendByteBlockUnsafe bytes)
    (arrayFromList (filterMap (inputBinding state) object.references))

inputBinding : ReplSession -> Reference -> Option (String, String, VmValue)
inputBinding state (GlobalImport owner name) = match omLookup name state.symbols
  Some b if b.owner == owner => Some (owner, name, b.savedValue)
  _ => None
inputBinding _ _ = None

checkInputOwner : ReplInput -> BytecodeObject -> Result String Unit
checkInputOwner input object =
  if object.moduleName == input.owner then
    Ok ()
  else
    Err "compiled object belongs to a different REPL input"

-- The two tables change together only after every requested value is available.
export
acceptDeclarations : ReplInput ->
  BytecodeObject ->
  List (String, PubScheme) ->
  <IO> Result String ReplSession
acceptDeclarations input object names = do
  let state = input.prior
  _ <- checkInputOwner input object
  _ <- if input.expressionOnly then Err "expected REPL declarations" else Ok ()
  let owner = object.moduleName
  saved <- savedBindings input object (valueNames input names)
  Ok
    (fold
      install
      (declaring owner input.codeDecls { state |
        history = appendInput input state.history,
        beforeResult = None,
      })
      saved)

-- The session holding the source module [input] was prepared from
-- (`prepareModule`). Its bindings answer the references of the inputs after
-- it and enter no scope: a name of the module is in scope where an input
-- imports it. A name the object keeps no binding for is one nothing outside
-- the module can reach.
export
acceptModule : ReplInput ->
  BytecodeObject ->
  List (String, PubScheme) ->
  <IO> Result String ReplSession
acceptModule input object names = do
  let state = input.prior
  _ <- checkInputOwner input object
  let owner = object.moduleName
  let refs = definedReferences object
  let bound =
    filter
      ((name, _) => omHasKey (mangledName owner name) refs)
      (valueNames input names)
  saved <- savedBindings input object bound
  Ok
    (fold
      ((acc : ReplSession) (_, b) => { acc |
        symbols = omInsert (b : Binding).symbol b acc.symbols,
      })
      { state |
        history = appendInput input state.history,
        beforeResult = None,
        sourceModules = owner :: state.sourceModules,
      }
      saved)

-- [names] without the methods of the interfaces [input] declares: a method
-- is published with the input's values and is no value of its own, since the
-- instances answer for it.
valueNames : ReplInput -> List (String, PubScheme) -> List (String, PubScheme)
valueNames input names =
  let methods = inputMethods input
  filter ((name, _) => not (elem name methods)) names

-- The interface methods [input] declares.
export
inputMethods : ReplInput -> List String
inputMethods input = flatMap declaredMethods input.codeDecls

-- The reference of each global and each top-level function [object] defines,
-- by symbol.
definedReferences : BytecodeObject -> OrdMap Int
definedReferences object =
  let functions = arrayFromList object.functions
  let index acc (i, ref) = match ref
    GlobalDefinition name => omInsert name i acc
    BytecodeFunction target => match A.get target functions
      Some f if (f : FunctionCode).argumentCount > 0 && f.captureCount == 0 =>
        omInsert f.name i acc
      _ => acc
    _ => acc
  fold index omEmpty (indexed object.references)

-- The binding of each of [names], read from [object] once it is loaded over
-- the session [input] was prepared in. Nothing is loaded unless every name
-- has a binding the session can keep.
savedBindings : ReplInput ->
  BytecodeObject ->
  List (String, PubScheme) ->
  <IO> Result String (List (String, Binding))
savedBindings input object names = do
  let refs = definedReferences object
  let owner = object.moduleName
  exports <- traverse
    ((name, scheme) =>
      let symbol = mangledName owner name
      match omLookup symbol refs
        None => Err ("no VM binding for " ++ name)
        Some _ if not (isEmpty (liveCells name scheme)) =>
          Err ("add a type annotation for '" ++ name ++ "' before saving it")
        Some i => Ok (name, symbol, scheme, i))
    names
  program <- loadInput input.prior object
  let read (name, symbol, scheme, i) = do
    value <- vmReadBinding program i
    Ok (name, Binding owner symbol name scheme value)
  traverse read exports

-- A completed expression exports the value of its checked main. Later inputs
-- import that value as it. Effects inside a returned function stay on the arrow.
export
acceptExpression : ReplInput ->
  BytecodeObject ->
  CheckedProgram ->
  <IO> Result String (ReplSession, VmValue)
acceptExpression input object checked = do
  let owner = input.owner
  _ <- checkInputOwner input object
  _ <- if input.expressionOnly then
    Ok ()
  else
    Err "expected a single REPL expression"
  let state = input.prior
  -- Each expression exports only it. A declaration pins the value it saw,
  -- and breaks the run of results that the next expression can replace.
  let base = optionOr state state.beforeResult
  (stored, completed) <- saveMainType owner resultName checked base.completed
  entry <- expressionEntry object
  program <- loadInput state object
  value <- vmRunValue program entry
  let binding =
    Binding owner (mangledName owner resultName) resultName stored value
  let next = { base |
    history = appendInput input base.history,
    beforeResult = Some base,
    completed = completed,
  }
  Ok (install next ("it", binding), value)

expressionEntry : BytecodeObject -> Result String Int
expressionEntry object =
  match (filter
    ((_, f) =>
      (f : FunctionCode).name == "main"
        && f.argumentCount == 0
        && f.captureCount == 0)
    (indexed object.functions))
    [(i, _)] => Ok i
    _ => Err "missing unique nullary expression entry"

-- The scheme `acceptExpression` would save for this expression, without
-- evaluating it.
export
expressionScheme : ReplInput -> CheckedProgram -> Result String PubScheme
expressionScheme input checked =
  let base = optionOr input.prior input.prior.beforeResult
  map fst (saveMainType input.owner resultName checked base.completed)

-- The value of a checked expression, which the session does not keep.
export
runExpression : ReplInput -> BytecodeObject -> <IO> Result String VmValue
runExpression input object = do
  _ <- checkInputOwner input object
  entry <- expressionEntry object
  program <- loadInput input.prior object
  vmRunValue program entry

-- The session with the last result as its only name: what an expression over
-- `it` sees when no session definition may stand in for a prelude name.
export
resultOnly : ReplSession -> ReplSession
resultOnly state = { state |
  scope = match omLookup "it" state.scope
    Some b => omInsert "it" b omEmpty
    None => omEmpty,
  importedNames = omEmpty,
  importedModules = filter bareImport state.importedModules,
}

aliasImport : Decl -> Bool
aliasImport (DUse _ (UseAlias _ _) _) = True
aliasImport _ = False

bareImport : Decl -> Bool
bareImport (DUse _ (UseName _) _) = True
bareImport _ = False

-- Each name the session binds with its scheme, in name order.
export
sessionBindings : ReplSession -> List (String, PubScheme)
sessionBindings state =
  M.foldRightWithKey
    (name b acc => (name, (b : Binding).scheme) :: acc)
    []
    state.scope

install : ReplSession -> (String, Binding) -> ReplSession
install current (name, b) = { current |
  symbols = omInsert b.symbol b current.symbols,
  scope = omInsert name b current.scope,
  sessionMethods = omDelete name current.sessionMethods,
  importedNames = omDelete name current.importedNames,
}

-- What [decl] of the module [owner] declares in the type namespace, by name.
declaredTypes : String -> Decl -> List (String, Declared)
declaredTypes owner (DData { dataName = name, dataCtors = variants }) = [
  (
    name,
    Declared
      owner
      (UseMember name True noDeclLoc None)
      (map variantName variants),
  ),
]
declaredTypes owner (DNewtype { newtypeName = name, newtypeCtor = ctor }) =
  [(name, Declared owner (UseMember name True noDeclLoc None) [ctor])]
declaredTypes owner (DTypeAlias { tyAliasName = name }) =
  [(name, Declared owner (UseMember name False noDeclLoc None) [])]
declaredTypes owner (DInterface { name = name, ... }) =
  [(name, Declared owner (UseMember name False noDeclLoc None) [])]
declaredTypes owner (DEffect _ name _ _ _ _) =
  [(name, Declared owner (UseMember name False noDeclLoc None) [])]
declaredTypes owner (DAttrib _ d) = declaredTypes owner d
declaredTypes _ _ = []

-- The interface methods [decl] declares.
declaredMethods : Decl -> List String
declaredMethods (DInterface { methods = ms, ... }) =
  map ((IfaceMethod name _ _ _) => name) ms
declaredMethods (DAttrib _ d) = declaredMethods d
declaredMethods _ = []

-- The session once the module [owner] has declared [decls]: a name declared
-- again, and an earlier type one of whose constructors is declared again, give
-- way to the new declaration; a method takes its name from an earlier value.
declaring : String -> List Decl -> ReplSession -> ReplSession
declaring owner decls before =
  let state = fold importing before (filter libraryImport decls)
  let types = flatMap (declaredTypes owner) decls
  let methods = flatMap declaredMethods decls
  if all definesOnlyValues (filter (d => not (isImport d)) decls) then
    state
  else
    let ctors = flatMap ((_, d) => (d : Declared).declaredCtors) types
    let standing =
      M.filterWithKey
        (_ d => not (any (c => elem c ctors) (d : Declared).declaredCtors))
        state.sessionTypes
    { state |
      sessionTypes = fold (acc (name, d) => omInsert name d acc) standing types,
      sessionMethods =
        fold (acc name => omInsert name owner acc) state.sessionMethods methods,
      scope = fold (acc name => omDelete name acc) state.scope methods,
      sessionInstances = state.sessionInstances ++ [owner],
      importedNames =
        fold
          (acc name => omDelete name acc)
          state.importedNames
          (map fst types ++ methods),
    }

-- Whether [decl] imports a library module: an input's module is `@repl<N>`,
-- which no source spells.
libraryImport : Decl -> Bool
libraryImport (DUse _ path _) = match importedModule path
  [owner] => not (startsWith "@" owner)
  _ => True
libraryImport _ = False

-- The name a member binds in the module that imports it.
memberName : UseMember -> String
memberName (UseMember origin _ _ alias) = optionOr origin alias

sameImport : Decl -> Decl -> Bool
sameImport (DUse _ (UseName a) _) (DUse _ (UseName b) _) = a == b
sameImport (DUse _ (UseWild a) _) (DUse _ (UseWild b) _) = a == b
sameImport (DUse _ (UseAlias a x) _) (DUse _ (UseAlias b y) _) =
  a == b && x == y
sameImport _ _ = False

opening : ReplSession -> Decl -> ReplSession
opening state decl =
  if any (sameImport decl) state.importedModules then
    state
  else
    { state | importedModules = state.importedModules ++ [decl] }

-- The latest declaration of a name wins: a member imported under a name the
-- session bound takes the name.
bindingMember : List String -> ReplSession -> UseMember -> ReplSession
bindingMember path state member =
  let name = memberName member
  { state |
    importedNames = omInsert name (path, member) state.importedNames,
    scope = omDelete name state.scope,
    sessionTypes = omDelete name state.sessionTypes,
    sessionMethods = omDelete name state.sessionMethods,
  }

-- [state] once an input has imported a library module by [decl]: its
-- instances are in scope from then on, and so is what the import names.  A
-- `UseName` of several segments names a member of a module, and one of a single
-- segment the module itself, dots included.
importing : ReplSession -> Decl -> ReplSession
importing state (DUse _ path _) =
  let modulePath = importedModule path
  let bare = DUse False (UseName [joinDot modulePath]) noDeclLoc
  let opened = opening state bare
  let spelled = DUse False path noDeclLoc
  match path
    UseGroup _ members =>
      fold (bindingMember modulePath) (qualifying opened modulePath) members
    UseName written =>
      let member =
        map
          (name => UseMember name False noDeclLoc None)
          (singleImportName written)
      fold
        (bindingMember modulePath)
        (qualifying opened modulePath)
        (toList member)
    UseWild _ => qualifying (opening opened spelled) modulePath
    UseAlias _ _ => opening opened spelled
importing state _ = state

-- [state] with the module at [path] under its own qualifier, which every
-- import but `as` binds.  The session holds it as the alias import it stands
-- for, so each later input reads it with the session's written aliases.
qualifying : ReplSession -> List String -> ReplSession
qualifying state path = opening state (qualifierImport path noDeclLoc)

isImport : Decl -> Bool
isImport (DUse _ _ _) = True
isImport _ = False

-- An input sees the latest value of each name, except where it declares its own.
-- A previously compiled function keeps the module imports under which it was built.
export
inputDecls : ReplSession -> List Decl -> List Decl
inputDecls state local =
  let (values, methods) = declaredValueSets local
  let add grouped name binding =
    if omHasKey name values || omHasKey name methods then
      grouped
    else
      let origin = (binding : Binding).declaredAs
      let alias = if name == origin then None else Some name
      M.insertWith
        (++)
        binding.owner
        [UseMember origin False noDeclLoc alias]
        grouped
  let grouped =
    M.foldRightWithKey (name b acc => add acc name b) omEmpty state.scope
  let ownTypes = flatMap (declaredTypes "") local
  let ownCtors = flatMap ((_, d) => (d : Declared).declaredCtors) ownTypes
  let visible name d =
    not (any (t => fst t == name) ownTypes)
      && not (any (c => elem c ownCtors) (d : Declared).declaredCtors)
  let typed =
    M.foldRightWithKey
      (name d acc =>
        if visible name d then
          M.insertWith (++) (d : Declared).declaredIn [d.declaredMember] acc
        else
          acc)
      grouped
      state.sessionTypes
  let named =
    M.foldRightWithKey
      (name owner acc =>
        if omHasKey name values || omHasKey name methods then
          acc
        else
          M.insertWith (++) owner [UseMember name False noDeclLoc None] acc)
      typed
      state.sessionMethods
  let imported =
    M.foldRightWithKey
      (owner members ds =>
        DUse False (UseGroup [owner] members) noDeclLoc :: ds)
      []
      named
  let instances =
    map (owner => DUse False (UseName [owner]) noDeclLoc) state.sessionInstances
  -- What the user imported earlier, less what this input imports or declares
  -- itself.
  let ownImports = filter libraryImport local
  let ownMembers =
    flatMap
      (d => match d
        DUse _ (UseGroup _ members) _ => map memberName members
        _ => [])
      ownImports
  let opened =
    filter (d => not (any (sameImport d) ownImports)) state.importedModules
  let carried =
    M.foldRightWithKey
      (name (path, member) acc =>
        if omHasKey name values
          || omHasKey name methods
          || any (t => fst t == name) ownTypes
          || elem name ownMembers then
          acc
        else
          DUse False (UseGroup path [member]) noDeclLoc :: acc)
      []
      state.importedNames
  instances ++ opened ++ carried ++ imported ++ map exportValue local

exportValue : Decl -> Decl
exportValue (DTypeSig _ name ty loc) = DTypeSig True name ty loc
exportValue (DFunDef _ name pats body loc id) =
  DFunDef True name pats body loc id
exportValue (DLetGroup _ binds) = DLetGroup True binds
exportValue (DAttrib attr d) = DAttrib attr (exportValue d)
exportValue (d@(DData { dataName = _ })) = DData { d | dataVis = VisPublic }
-- No module exports a newtype's constructor, and every later input is another module
-- of the session, so a newtype is declared as the `data` of its one constructor.
exportValue (DNewtype { newtypeName, newtypeParams, newtypeParamKinds, newtypeCtor, newtypeCtorBinders, newtypeFieldTy, newtypeDerives, newtypeOrigin, newtypeNameLoc, ... }) = DData {
  dataVis = VisPublic,
  dataName = newtypeName,
  dataParams = newtypeParams,
  dataParamKinds = newtypeParamKinds,
  dataCtors = [Variant newtypeCtor (ConPos [newtypeFieldTy])],
  dataCtorBinders = [newtypeCtorBinders],
  dataDerives = newtypeDerives,
  dataOrigin = newtypeOrigin,
  dataExtern = False,
  dataNameLoc = newtypeNameLoc,
  dataCtorLocs = [newtypeNameLoc],
}
exportValue (d@(DTypeAlias { tyAliasName = _ })) =
  DTypeAlias { d | tyAliasPub = True }
exportValue (d@(DInterface { ifaceOrigin = _ })) = DInterface { d | pub = True }
exportValue (d@(DImpl { implOrigin = _ })) = DImpl { d | pub = True }
exportValue (DEffect _ name domain axes origin loc) =
  DEffect True name domain axes origin loc
exportValue (d@(DExtern _ | DUse _ _ _ | DProp _ _ _ _ _ | DTest _ _ _ _)) = d
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EvEntry" true) (mem "EvId" true) (mem "EvTable" false) (mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "Pat" true) (mem "Loc" false) (mem "UsePath" true) (mem "UseMember" true) (mem "DataVis" true) (mem "Variant" true) (mem "ConPayload" true) (mem "IfaceMethod" true) (mem "noDeclLoc" false) (mem "noBinderId" false) (mem "variantName" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "importedModule" false) (mem "qualifierImport" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" true) (mem "ResError" false) (mem "ResolvedModule" false) (mem "ResolvedProgram" false) (mem "assembleResolved" false) (mem "resolveModuleIn" false) (mem "resolvedModuleErrors" false) (mem "resolvedExports" false) (mem "stampDeclOrigins" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" false) (mem "singleImportName" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "freshModuleSerial" false) (mem "moduleSourceKey" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredValueSets" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "encodeObject" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedBinding" true) (mem "LinkedInstance" false) (mem "LinkedRows" false) (mem "linkedRowsOf" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinDot" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangledName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "CheckedProgram" false) (mem "CompletedMains" false) (mem "emptyCompletedMains" false) (mem "saveMainType" false) (mem "liveCells" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "StepKeys" true))))
(DUse false (UseAlias ("map") "M"))
(DData Private "Binding" () ((variant "Binding" (ConNamed (field "owner" (TyCon "String")) (field "symbol" (TyCon "String")) (field "declaredAs" (TyCon "String")) (field "scheme" (TyCon "PubScheme")) (field "savedValue" (TyCon "VmValue"))))) ())
(DData Private "Declared" () ((variant "Declared" (ConNamed (field "declaredIn" (TyCon "String")) (field "declaredMember" (TyCon "UseMember")) (field "declaredCtors" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "LibraryModule" () ((variant "LibraryModule" (ConNamed (field "libraryId" (TyCon "String")) (field "libraryPath" (TyCon "String")) (field "librarySource" (TyCon "String")) (field "libraryDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "libraryLinked" (TyCon "Bool"))))) ())
(DData Private "History" () ((variant "History" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "terminal" (TyCon "ResolvedModule")) (field "known" (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))) (field "past" (TyApp (TyCon "List") (TyCon "ResolvedModule"))) (field "codeUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "keys" (TyApp (TyCon "List") (TyCon "String"))) (field "evidence" (TyCon "EvTable"))))) ())
(DData Abstract "ReplSession" () ((variant "ReplSession" (ConNamed (field "machine" (TyCon "VmSession")) (field "symbols" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "scope" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "history" (TyCon "History")) (field "completed" (TyCon "CompletedMains")) (field "beforeResult" (TyApp (TyCon "Option") (TyCon "ReplSession"))) (field "sessionTypes" (TyApp (TyCon "OrdMap") (TyCon "Declared"))) (field "sessionMethods" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sessionInstances" (TyApp (TyCon "List") (TyCon "String"))) (field "linkedInstances" (TyApp (TyCon "List") (TyCon "LinkedInstance"))) (field "typeIdentity" (TyApp (TyCon "Option") (TyCon "PackageIdentity"))) (field "sessionLibraries" (TyApp (TyCon "List") (TyCon "String"))) (field "importedNames" (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "UseMember")))) (field "importedModules" (TyApp (TyCon "List") (TyCon "Decl"))) (field "sourceModules" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "openSession" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession"))))))
(DFunDef false "openSession" ((PVar "walk") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmOpenSession") (EVar "args"))) (ELam ((PVar "machine")) (ELet false (PVar "end") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "walk")) (EVar "None")) (EVar "omEmpty")) (ELit (LString "@repl-check"))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplSession") (EVar "machine")) (EVar "omEmpty")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "History") (EVar "walk")) (EVar "end")) (EVar "omEmpty")) (EListLit)) (EListLit)) (EListLit)) (EListLit))) (EVar "emptyCompletedMains")) (EVar "None")) (EVar "omEmpty")) (EVar "omEmpty")) (EListLit)) (EListLit)) (EVar "None")) (EListLit)) (EVar "omEmpty")) (EListLit)) (EListLit)))))))
(DData Abstract "ReplInput" () ((variant "ReplInput" (ConNamed (field "prior" (TyCon "ReplSession")) (field "owner" (TyCon "String")) (field "unit" (TyCon "ResolvedModule")) (field "codeDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "source" (TyCon "String")) (field "expressionOnly" (TyCon "Bool")) (field "elaborated" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "EvTable"))))))) ())
(DTypeSig true "prepareInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput"))))))
(DFunDef false "prepareInput" ((PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PTuple (PVar "values") PWild) (EApp (EVar "declaredValueSets") (EVar "parsed"))) (DoLet false false (PVar "decls") (EIf (EApp (EApp (EVar "omHasKey") (ELit (LString "main"))) (EVar "values")) (EVar "parsed") (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "noDeclLoc")) (EVar "noBinderId")) (EVar "parsed")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "False")) (EVar "state")) (EVar "source")) (EVar "decls")))))
(DTypeSig false "resultName" (TyCon "String"))
(DFunDef false "resultName" () (ELit (LString "$replValue")))
(DTypeSig true "prepareExpression" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepareExpression" ((PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EBlock (DoLet false false (PVar "compute") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "resultName")) (EListLit (EApp (EVar "PLit") (EVar "LUnit")))) (EVar "body")) (EVar "site")) (EVar "noBinderId"))) (DoLet false false (PVar "enter") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (ELit (LString "main"))) (EListLit)) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "ELoc") (EVar "site")) (EApp (EVar "EVar") (EVar "resultName")))) (EApp (EVar "ELit") (EVar "LUnit")))) (EVar "site")) (EVar "noBinderId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "True")) (EVar "state")) (EVar "source")) (EListLit (EVar "compute") (EVar "enter"))))))
(DTypeSig true "prepareQuery" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepareQuery" ((PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EBlock (DoLet false false (PVar "compute") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "resultName")) (EListLit (EApp (EVar "PLit") (EVar "LUnit")))) (EVar "body")) (EVar "site")) (EVar "noBinderId"))) (DoLet false false (PVar "enter") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "site")) (EVar "noBinderId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "True")) (EVar "state")) (EVar "source")) (EListLit (EVar "compute") (EVar "enter"))))))
(DTypeSig false "prepare" (TyFun (TyCon "Bool") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepare" ((PVar "expressionOnly") (PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoLet false false (PVar "owner") (EBinOp "++" (ELit (LString "@repl")) (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit))))) (DoLet false false (PVar "aliases") (EApp (EApp (EVar "filter") (EVar "aliasImport")) (EFieldAccess (EVar "state") "importedModules"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EBinOp "++" (EVar "aliases") (EVar "parsed")))) (DoLet false false (PVar "local") (EApp (EApp (EVar "inputDecls") (EVar "state")) (EVar "own"))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EFieldAccess (EVar "h") "walk")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EVar "owner")) (EVar "local"))) (DoExpr (EMatch (EApp (EVar "resolvedModuleErrors") (EVar "m")) (arm (PList) () (EBlock (DoLet false false (PVar "surface") (EIf (EApp (EApp (EVar "all") (EVar "definesOnlyValues")) (EVar "own")) (EApp (EApp (EVar "map") (EVar "exportValue")) (EVar "own")) (EVar "local"))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplInput") (EVar "state")) (EVar "owner")) (EVar "m")) (EVar "surface")) (EVar "source")) (EVar "expressionOnly")) (EVar "None")))))) (arm (PVar "errors") () (EApp (EVar "Err") (EVar "errors")))))))
(DTypeSig false "definesOnlyValues" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "definesOnlyValues" ((POr (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DLetGroup" PWild PWild))) (EVar "True"))
(DFunDef false "definesOnlyValues" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definesOnlyValues") (EVar "d")))
(DFunDef false "definesOnlyValues" (PWild) (EVar "False"))
(DTypeSig true "inputCodeUnits" (TyFun (TyCon "ReplInput") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "inputCodeUnits" ((PVar "input") (PVar "current")) (EApp (EVar "reverse") (EBinOp "::" (ETuple (EFieldAccess (EVar "input") "owner") (EVar "current")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "codeUnits"))))
(DTypeSig true "checkedAs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "EvTable") (TyFun (TyCon "ReplInput") (TyCon "ReplInput")))))
(DFunDef false "checkedAs" ((PVar "current") (PVar "evidence") (PVar "input")) (EIf (EApp (EApp (EVar "all") (EVar "definesOnlyValues")) (EFieldAccess (EVar "input") "codeDecls")) (EVar "input") (EBlock (DoLet false false (PVar "kept") (EIf (EApp (EVar "isEmpty") (EApp (EVar "inputMethods") (EVar "input"))) (EListLit) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "evidenceOwner") (EVar "e")) (EFieldAccess (EVar "input") "owner")))) (EVar "evidence")))) (DoExpr (ERecordUpdate (EVar "input") ((fa "elaborated" (EApp (EVar "Some") (ETuple (EVar "current") (EVar "kept"))))))))))
(DTypeSig true "inputEvidence" (TyFun (TyCon "ReplInput") (TyFun (TyCon "EvTable") (TyCon "EvTable"))))
(DFunDef false "inputEvidence" ((PVar "input") (PVar "checked")) (EBlock (DoLet false false (PVar "kept") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "evidence")) (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "evidenceOwner")) (EVar "kept"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "evidenceOwner") (EVar "e"))) (EVar "owners"))))) (EVar "checked"))))))
(DTypeSig false "evidenceOwner" (TyFun (TyCon "EvEntry") (TyCon "String")))
(DFunDef false "evidenceOwner" ((PCon "EvEntry" (PCon "EvId" (PVar "m") PWild) PWild)) (EVar "m"))
(DTypeSig false "appendInput" (TyFun (TyCon "ReplInput") (TyFun (TyCon "History") (TyCon "History"))))
(DFunDef false "appendInput" ((PVar "input") (PVar "h")) (EBlock (DoLet false false (PVar "known") (EMatch (EApp (EVar "resolvedExports") (EFieldAccess (EVar "input") "unit")) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "input") "owner")) (EVar "exports")) (EFieldAccess (EVar "h") "known"))) (arm (PCon "None") () (EFieldAccess (EVar "h") "known")))) (DoExpr (ERecordUpdate (EVar "h") ((fa "known" (EVar "known")) (fa "past" (EBinOp "::" (EFieldAccess (EVar "input") "unit") (EFieldAccess (EVar "h") "past"))) (fa "codeUnits" (EBinOp "::" (ETuple (EFieldAccess (EVar "input") "owner") (EApp (EApp (EVar "stampDeclOrigins") (EFieldAccess (EVar "input") "owner")) (EApp (EApp (EApp (EVar "option") (EFieldAccess (EVar "input") "codeDecls")) (EVar "fst")) (EFieldAccess (EVar "input") "elaborated")))) (EFieldAccess (EVar "h") "codeUnits"))) (fa "keys" (EBinOp "::" (EFieldAccess (EVar "input") "source") (EFieldAccess (EVar "h") "keys"))) (fa "evidence" (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "snd")) (EFieldAccess (EVar "input") "elaborated")) (EFieldAccess (EVar "h") "evidence"))))))))
(DTypeSig true "inputOwner" (TyFun (TyCon "ReplInput") (TyCon "String")))
(DFunDef false "inputOwner" ((PVar "input")) (EFieldAccess (EVar "input") "owner"))
(DTypeSig true "inputLibraries" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "inputLibraries" ((PVar "input")) (EFieldAccess (EFieldAccess (EVar "input") "prior") "sessionLibraries"))
(DTypeSig true "inputIncrements" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "inputIncrements" ((PVar "input")) (EBlock (DoLet false false (PVar "state") (EFieldAccess (EVar "input") "prior")) (DoExpr (EBinOp "::" (EFieldAccess (EVar "input") "owner") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "mid")) (EFieldAccess (EVar "state") "sessionLibraries"))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "mid")) (EFieldAccess (EVar "state") "sourceModules")))))) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EFieldAccess (EVar "state") "history") "codeUnits")))))))
(DTypeSig true "inputCompiled" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "inputCompiled" ((PVar "input")) (EBinOp "++" (EApp (EVar "inputIncrements") (EVar "input")) (EFieldAccess (EFieldAccess (EVar "input") "prior") "sourceModules")))
(DTypeSig true "holdsModule" (TyFun (TyCon "String") (TyFun (TyCon "ReplSession") (TyCon "Bool"))))
(DFunDef false "holdsModule" ((PVar "mid") (PVar "state")) (EApp (EApp (EVar "elem") (EVar "mid")) (EFieldAccess (EVar "state") "sourceModules")))
(DTypeSig false "compilationKey" (TyFun (TyCon "LibraryModule") (TyCon "String")))
(DFunDef false "compilationKey" ((PVar "m")) (EApp (EApp (EApp (EVar "moduleSourceKey") (EFieldAccess (EVar "m") "libraryId")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "libraryPath"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit))))) (ELit (LString "")))) (EFieldAccess (EVar "m") "librarySource")))
(DTypeSig true "prepareModule" (TyFun (TyCon "ReplSession") (TyFun (TyCon "LibraryModule") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))
(DFunDef false "prepareModule" ((PVar "state") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoLet false false (PTuple (PVar "values") PWild) (EApp (EVar "declaredValueSets") (EFieldAccess (EVar "m") "libraryDecls"))) (DoLet false false (PVar "entered") (EIf (EApp (EApp (EVar "omHasKey") (ELit (LString "main"))) (EVar "values")) (EFieldAccess (EVar "m") "libraryDecls") (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "noDeclLoc")) (EVar "noBinderId")) (EFieldAccess (EVar "m") "libraryDecls")))) (DoLet false false (PVar "decls") (EApp (EApp (EVar "desugarIn") (EFieldAccess (EVar "m") "libraryId")) (EVar "entered"))) (DoLet false false (PVar "unit") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EFieldAccess (EVar "h") "walk")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EFieldAccess (EVar "m") "libraryId")) (EVar "decls"))) (DoExpr (EMatch (EApp (EVar "resolvedModuleErrors") (EVar "unit")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplInput") (EVar "state")) (EFieldAccess (EVar "m") "libraryId")) (EVar "unit")) (EVar "decls")) (EApp (EVar "compilationKey") (EVar "m"))) (EVar "False")) (EVar "None")))) (arm (PVar "errors") () (EApp (EVar "Err") (EVar "errors")))))))
(DTypeSig true "withLibraries" (TyFun (TyApp (TyCon "List") (TyCon "LibraryModule")) (TyFun (TyCon "ReplSession") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplSession")))))
(DFunDef false "withLibraries" ((PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "withLibraries" ((PCons (PVar "m") (PVar "rest")) (PVar "state")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoExpr (EIf (EApp (EApp (EVar "elem") (EFieldAccess (EVar "m") "libraryId")) (EFieldAccess (EVar "state") "sessionLibraries")) (EApp (EApp (EVar "withLibraries") (EVar "rest")) (EVar "state")) (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EVar "stampDeclOrigins") (EFieldAccess (EVar "m") "libraryId")) (EApp (EApp (EVar "desugarIn") (EFieldAccess (EVar "m") "libraryId")) (EFieldAccess (EVar "m") "libraryDecls")))) (DoLet false false (PVar "trusting") (ERecordUpdate (EFieldAccess (EVar "h") "walk") ((fa "rwAllowInternal" (EVar "True"))))) (DoLet false false (PVar "unit") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "trusting")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EFieldAccess (EVar "m") "libraryId")) (EVar "decls"))) (DoExpr (EMatch (ETuple (EApp (EVar "resolvedModuleErrors") (EVar "unit")) (EApp (EVar "resolvedExports") (EVar "unit"))) (arm (PTuple (PList) (PCon "Some" (PVar "exports"))) () (EApp (EApp (EVar "withLibraries") (EVar "rest")) (ERecordUpdate (EVar "state") ((fa "history" (ERecordUpdate (EVar "h") ((fa "known" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "libraryId")) (EVar "exports")) (EFieldAccess (EVar "h") "known"))) (fa "past" (EBinOp "::" (EVar "unit") (EFieldAccess (EVar "h") "past"))) (fa "codeUnits" (EBinOp "::" (ETuple (EFieldAccess (EVar "m") "libraryId") (EVar "decls")) (EFieldAccess (EVar "h") "codeUnits"))) (fa "keys" (EBinOp "::" (EApp (EApp (EApp (EVar "moduleSourceKey") (EFieldAccess (EVar "m") "libraryId")) (EFieldAccess (EVar "m") "libraryPath")) (EFieldAccess (EVar "m") "librarySource")) (EFieldAccess (EVar "h") "keys")))))) (fa "sessionLibraries" (EBinOp "::" (EFieldAccess (EVar "m") "libraryId") (EFieldAccess (EVar "state") "sessionLibraries"))))))) (arm (PTuple (PVar "errors") PWild) () (EApp (EVar "Err") (EVar "errors"))))))))))
(DTypeSig true "inputProgram" (TyFun (TyCon "ReplInput") (TyCon "ResolvedProgram")))
(DFunDef false "inputProgram" ((PVar "input")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EFieldAccess (EVar "input") "prior") "history")) (DoExpr (EApp (EApp (EVar "assembleResolved") (EFieldAccess (EVar "h") "walk")) (EApp (EVar "reverse") (EBinOp "::" (EFieldAccess (EVar "h") "terminal") (EBinOp "::" (EFieldAccess (EVar "input") "unit") (EFieldAccess (EVar "h") "past"))))))))
(DTypeSig true "inputSteps" (TyFun (TyCon "ReplInput") (TyCon "StepKeys")))
(DFunDef false "inputSteps" ((PVar "input")) (EBlock (DoLet false false (PVar "current") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "input") "source")))) (DoExpr (EApp (EApp (EVar "RecordingWithValues") (EApp (EVar "reverse") (EBinOp "::" (EVar "None") (EBinOp "::" (EVar "current") (EApp (EApp (EVar "map") (EVar "Some")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "keys")))))) (EFieldAccess (EFieldAccess (EVar "input") "prior") "completed")))))
(DTypeSig true "bindingScheme" (TyFun (TyCon "String") (TyFun (TyCon "ReplSession") (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "bindingScheme" ((PVar "name") (PVar "state")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "scheme"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "scope"))))
(DTypeSig true "sessionRows" (TyFun (TyCon "ReplSession") (TyCon "LinkedRows")))
(DFunDef false "sessionRows" ((PVar "state")) (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EVar "LinkedBinding") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "symbol")) (EFieldAccess (EVar "b") "owner")) (ELit (LInt 0))) (EApp (EVar "length") (EFieldAccess (EFieldAccess (EVar "b") "scheme") "psContext"))))) (EApp (EVar "M.values") (EFieldAccess (EVar "state") "symbols")))) (EFieldAccess (EVar "state") "linkedInstances")) (EListLit)))
(DTypeSig true "sessionTypeIdentity" (TyFun (TyCon "ReplSession") (TyApp (TyCon "Option") (TyCon "PackageIdentity"))))
(DFunDef false "sessionTypeIdentity" ((PVar "state")) (EFieldAccess (EVar "state") "typeIdentity"))
(DTypeSig true "linkedWith" (TyFun (TyApp (TyCon "List") (TyCon "LinkedInstance")) (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "ReplSession") (TyCon "ReplSession")))))
(DFunDef false "linkedWith" ((PVar "instances") (PVar "identity") (PVar "state")) (ERecordUpdate (EVar "state") ((fa "linkedInstances" (EBinOp "++" (EFieldAccess (EVar "state") "linkedInstances") (EVar "instances"))) (fa "typeIdentity" (EApp (EVar "Some") (EVar "identity"))))))
(DTypeSig true "loadInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "BytecodeObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram"))))))
(DFunDef false "loadInput" ((PVar "state") (PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EApp (EVar "vmLoadInput") (EFieldAccess (EVar "state") "machine")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "filterMap") (EApp (EVar "inputBinding") (EVar "state"))) (EFieldAccess (EVar "object") "references")))))))
(DTypeSig false "inputBinding" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Reference") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "VmValue"))))))
(DFunDef false "inputBinding" ((PVar "state") (PCon "GlobalImport" (PVar "owner") (PVar "name"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "symbols")) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "owner") (EVar "owner")))) (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name") (EFieldAccess (EVar "b") "savedValue")))) (arm PWild () (EVar "None"))))
(DFunDef false "inputBinding" (PWild PWild) (EVar "None"))
(DTypeSig false "checkInputOwner" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkInputOwner" ((PVar "input") (PVar "object")) (EIf (EBinOp "==" (EFieldAccess (EVar "object") "moduleName") (EFieldAccess (EVar "input") "owner")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "compiled object belongs to a different REPL input")))))
(DTypeSig true "acceptDeclarations" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))))
(DFunDef false "acceptDeclarations" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EApp (EVar "Err") (ELit (LString "expected REPL declarations"))) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "savedBindings") (EVar "input")) (EVar "object")) (EApp (EApp (EVar "valueNames") (EVar "input")) (EVar "names")))) (ELam ((PVar "saved")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "fold") (EVar "install")) (EApp (EApp (EApp (EVar "declaring") (EVar "owner")) (EFieldAccess (EVar "input") "codeDecls")) (ERecordUpdate (EVar "state") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "state") "history"))) (fa "beforeResult" (EVar "None")))))) (EVar "saved"))))))))))))
(DTypeSig true "acceptModule" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))))
(DFunDef false "acceptModule" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (ELet false (PVar "refs") (EApp (EVar "definedReferences") (EVar "object")) (ELet false (PVar "bound") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "name"))) (EVar "refs")))) (EApp (EApp (EVar "valueNames") (EVar "input")) (EVar "names"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "savedBindings") (EVar "input")) (EVar "object")) (EVar "bound"))) (ELam ((PVar "saved")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "b"))) (ELet false PWild (EAnnot (EVar "acc") (TyCon "ReplSession")) (ERecordUpdate (EVar "acc") ((fa "symbols" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "symbol")) (EVar "b")) (EFieldAccess (EVar "acc") "symbols")))))))) (ERecordUpdate (EVar "state") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "state") "history"))) (fa "beforeResult" (EVar "None")) (fa "sourceModules" (EBinOp "::" (EVar "owner") (EFieldAccess (EVar "state") "sourceModules")))))) (EVar "saved"))))))))))))
(DTypeSig false "valueNames" (TyFun (TyCon "ReplInput") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "valueNames" ((PVar "input") (PVar "names")) (EBlock (DoLet false false (PVar "methods") (EApp (EVar "inputMethods") (EVar "input"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EVar "methods"))))) (EVar "names")))))
(DTypeSig true "inputMethods" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "inputMethods" ((PVar "input")) (EApp (EApp (EVar "flatMap") (EVar "declaredMethods")) (EFieldAccess (EVar "input") "codeDecls")))
(DTypeSig false "definedReferences" (TyFun (TyCon "BytecodeObject") (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "definedReferences" ((PVar "object")) (EBlock (DoLet false false (PVar "functions") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "object") "functions"))) (DoLet false true (PVar "index") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "i") (PVar "ref"))) (EMatch (EVar "ref") (arm (PCon "GlobalDefinition" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "i")) (EVar "acc"))) (arm (PCon "BytecodeFunction" (PVar "target")) () (EMatch (EApp (EApp (EVar "A.get") (EVar "target")) (EVar "functions")) (arm (PCon "Some" (PVar "f")) ((GBool (EBinOp "&&" (EBinOp ">" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "argumentCount") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "f") "name")) (EVar "i")) (EVar "acc"))) (arm PWild () (EVar "acc")))) (arm PWild () (EVar "acc")))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "index")) (EVar "omEmpty")) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "references"))))))
(DTypeSig false "savedBindings" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Binding")))))))))
(DFunDef false "savedBindings" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "refs") (EApp (EVar "definedReferences") (EVar "object")) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EVar "refs")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "no VM binding for ")) (EVar "name")))) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "liveCells") (EVar "name")) (EVar "scheme")))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "add a type annotation for '")) (EVar "name")) (ELit (LString "' before saving it"))))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Ok") (ETuple (EVar "name") (EVar "symbol") (EVar "scheme") (EVar "i"))))))))) (EVar "names"))) (ELam ((PVar "exports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EFieldAccess (EVar "input") "prior")) (EVar "object"))) (ELam ((PVar "program")) (ELet false (PVar "read") (ELam ((PTuple (PVar "name") (PVar "symbol") (PVar "scheme") (PVar "i"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmReadBinding") (EVar "program")) (EVar "i"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EVar "symbol")) (EVar "name")) (EVar "scheme")) (EVar "value"))))))) (EApp (EApp (EVar "traverse") (EVar "read")) (EVar "exports"))))))))))
(DTypeSig true "acceptExpression" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyCon "CheckedProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "ReplSession") (TyCon "VmValue"))))))))
(DFunDef false "acceptExpression" ((PVar "input") (PVar "object") (PVar "checked")) (ELet false (PVar "owner") (EFieldAccess (EVar "input") "owner") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "expected a single REPL expression"))))) (ELam (PWild) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (ELet false (PVar "base") (EApp (EApp (EVar "optionOr") (EVar "state")) (EFieldAccess (EVar "state") "beforeResult")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "saveMainType") (EVar "owner")) (EVar "resultName")) (EVar "checked")) (EFieldAccess (EVar "base") "completed"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "stored") (PVar "completed")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "expressionEntry") (EVar "object"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EVar "state")) (EVar "object"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmRunValue") (EVar "program")) (EVar "entry"))) (ELam ((PVar "value")) (ELet false (PVar "binding") (EApp (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "resultName"))) (EVar "resultName")) (EVar "stored")) (EVar "value")) (ELet false (PVar "next") (ERecordUpdate (EVar "base") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "base") "history"))) (fa "beforeResult" (EApp (EVar "Some") (EVar "base"))) (fa "completed" (EVar "completed")))) (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "install") (EVar "next")) (ETuple (ELit (LString "it")) (EVar "binding"))) (EVar "value")))))))))))))))))))))))
(DTypeSig false "expressionEntry" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "expressionEntry" ((PVar "object")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "f"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "name") (ELit (LString "main"))) (EBinOp "==" (EFieldAccess (EVar "f") "argumentCount") (ELit (LInt 0)))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "functions"))) (arm (PList (PTuple (PVar "i") PWild)) () (EApp (EVar "Ok") (EVar "i"))) (arm PWild () (EApp (EVar "Err") (ELit (LString "missing unique nullary expression entry"))))))
(DTypeSig true "expressionScheme" (TyFun (TyCon "ReplInput") (TyFun (TyCon "CheckedProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PubScheme")))))
(DFunDef false "expressionScheme" ((PVar "input") (PVar "checked")) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "input") "prior")) (EFieldAccess (EFieldAccess (EVar "input") "prior") "beforeResult"))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "saveMainType") (EFieldAccess (EVar "input") "owner")) (EVar "resultName")) (EVar "checked")) (EFieldAccess (EVar "base") "completed"))))))
(DTypeSig true "runExpression" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmValue"))))))
(DFunDef false "runExpression" ((PVar "input") (PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "expressionEntry") (EVar "object"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EFieldAccess (EVar "input") "prior")) (EVar "object"))) (ELam ((PVar "program")) (EApp (EApp (EVar "vmRunValue") (EVar "program")) (EVar "entry")))))))))
(DTypeSig true "resultOnly" (TyFun (TyCon "ReplSession") (TyCon "ReplSession")))
(DFunDef false "resultOnly" ((PVar "state")) (ERecordUpdate (EVar "state") ((fa "scope" (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "it"))) (EFieldAccess (EVar "state") "scope")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "it"))) (EVar "b")) (EVar "omEmpty"))) (arm (PCon "None") () (EVar "omEmpty")))) (fa "importedNames" (EVar "omEmpty")) (fa "importedModules" (EApp (EApp (EVar "filter") (EVar "bareImport")) (EFieldAccess (EVar "state") "importedModules"))))))
(DTypeSig false "aliasImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "aliasImport" ((PCon "DUse" PWild (PCon "UseAlias" PWild PWild) PWild)) (EVar "True"))
(DFunDef false "aliasImport" (PWild) (EVar "False"))
(DTypeSig false "bareImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bareImport" ((PCon "DUse" PWild (PCon "UseName" PWild) PWild)) (EVar "True"))
(DFunDef false "bareImport" (PWild) (EVar "False"))
(DTypeSig true "sessionBindings" (TyFun (TyCon "ReplSession") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))
(DFunDef false "sessionBindings" ((PVar "state")) (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PVar "b") (PVar "acc")) (EBinOp "::" (ETuple (EVar "name") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "scheme")) (EVar "acc")))) (EListLit)) (EFieldAccess (EVar "state") "scope")))
(DTypeSig false "install" (TyFun (TyCon "ReplSession") (TyFun (TyTuple (TyCon "String") (TyCon "Binding")) (TyCon "ReplSession"))))
(DFunDef false "install" ((PVar "current") (PTuple (PVar "name") (PVar "b"))) (ERecordUpdate (EVar "current") ((fa "symbols" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "symbol")) (EVar "b")) (EFieldAccess (EVar "current") "symbols"))) (fa "scope" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "b")) (EFieldAccess (EVar "current") "scope"))) (fa "sessionMethods" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "current") "sessionMethods"))) (fa "importedNames" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "current") "importedNames"))))))
(DTypeSig false "declaredTypes" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Declared"))))))
(DFunDef false "declaredTypes" ((PVar "owner") (PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataCtors" (PVar "variants"))) false)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "True")) (EVar "noDeclLoc")) (EVar "None"))) (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "variants"))))))
(DFunDef false "declaredTypes" ((PVar "owner") (PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeCtor" (PVar "ctor"))) false)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "True")) (EVar "noDeclLoc")) (EVar "None"))) (EListLit (EVar "ctor"))))))
(DFunDef false "declaredTypes" ((PVar "owner") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name"))) false)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None"))) (EListLit)))))
(DFunDef false "declaredTypes" ((PVar "owner") (PRec "DInterface" ((rf "name" (PVar "name"))) true)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None"))) (EListLit)))))
(DFunDef false "declaredTypes" ((PVar "owner") (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None"))) (EListLit)))))
(DFunDef false "declaredTypes" ((PVar "owner") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declaredTypes") (EVar "owner")) (EVar "d")))
(DFunDef false "declaredTypes" (PWild PWild) (EListLit))
(DTypeSig false "declaredMethods" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredMethods" ((PRec "DInterface" ((rf "methods" (PVar "ms"))) true)) (EApp (EApp (EVar "map") (ELam ((PCon "IfaceMethod" (PVar "name") PWild PWild PWild)) (EVar "name"))) (EVar "ms")))
(DFunDef false "declaredMethods" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaredMethods") (EVar "d")))
(DFunDef false "declaredMethods" (PWild) (EListLit))
(DTypeSig false "declaring" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ReplSession") (TyCon "ReplSession")))))
(DFunDef false "declaring" ((PVar "owner") (PVar "decls") (PVar "before")) (EBlock (DoLet false false (PVar "state") (EApp (EApp (EApp (EVar "fold") (EVar "importing")) (EVar "before")) (EApp (EApp (EVar "filter") (EVar "libraryImport")) (EVar "decls")))) (DoLet false false (PVar "types") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredTypes") (EVar "owner"))) (EVar "decls"))) (DoLet false false (PVar "methods") (EApp (EApp (EVar "flatMap") (EVar "declaredMethods")) (EVar "decls"))) (DoExpr (EIf (EApp (EApp (EVar "all") (EVar "definesOnlyValues")) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "d"))))) (EVar "decls"))) (EVar "state") (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "d"))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredCtors"))) (EVar "types"))) (DoLet false false (PVar "standing") (EApp (EApp (EVar "M.filterWithKey") (ELam (PWild (PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EApp (EVar "elem") (EVar "c")) (EVar "ctors")))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredCtors"))))) (EFieldAccess (EVar "state") "sessionTypes"))) (DoExpr (ERecordUpdate (EVar "state") ((fa "sessionTypes" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "d"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "d")) (EVar "acc")))) (EVar "standing")) (EVar "types"))) (fa "sessionMethods" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "owner")) (EVar "acc")))) (EFieldAccess (EVar "state") "sessionMethods")) (EVar "methods"))) (fa "scope" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EVar "acc")))) (EFieldAccess (EVar "state") "scope")) (EVar "methods"))) (fa "sessionInstances" (EBinOp "++" (EFieldAccess (EVar "state") "sessionInstances") (EListLit (EVar "owner")))) (fa "importedNames" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EVar "acc")))) (EFieldAccess (EVar "state") "importedNames")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "types")) (EVar "methods"))))))))))))
(DTypeSig false "libraryImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "libraryImport" ((PCon "DUse" PWild (PVar "path") PWild)) (EMatch (EApp (EVar "importedModule") (EVar "path")) (arm (PList (PVar "owner")) () (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "owner")))) (arm PWild () (EVar "True"))))
(DFunDef false "libraryImport" (PWild) (EVar "False"))
(DTypeSig false "memberName" (TyFun (TyCon "UseMember") (TyCon "String")))
(DFunDef false "memberName" ((PCon "UseMember" (PVar "origin") PWild PWild (PVar "alias"))) (EApp (EApp (EVar "optionOr") (EVar "origin")) (EVar "alias")))
(DTypeSig false "sameImport" (TyFun (TyCon "Decl") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "sameImport" ((PCon "DUse" PWild (PCon "UseName" (PVar "a")) PWild) (PCon "DUse" PWild (PCon "UseName" (PVar "b")) PWild)) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "sameImport" ((PCon "DUse" PWild (PCon "UseWild" (PVar "a")) PWild) (PCon "DUse" PWild (PCon "UseWild" (PVar "b")) PWild)) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "sameImport" ((PCon "DUse" PWild (PCon "UseAlias" (PVar "a") (PVar "x")) PWild) (PCon "DUse" PWild (PCon "UseAlias" (PVar "b") (PVar "y")) PWild)) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EVar "x") (EVar "y"))))
(DFunDef false "sameImport" (PWild PWild) (EVar "False"))
(DTypeSig false "opening" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Decl") (TyCon "ReplSession"))))
(DFunDef false "opening" ((PVar "state") (PVar "decl")) (EIf (EApp (EApp (EVar "any") (EApp (EVar "sameImport") (EVar "decl"))) (EFieldAccess (EVar "state") "importedModules")) (EVar "state") (ERecordUpdate (EVar "state") ((fa "importedModules" (EBinOp "++" (EFieldAccess (EVar "state") "importedModules") (EListLit (EVar "decl"))))))))
(DTypeSig false "bindingMember" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ReplSession") (TyFun (TyCon "UseMember") (TyCon "ReplSession")))))
(DFunDef false "bindingMember" ((PVar "path") (PVar "state") (PVar "member")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "memberName") (EVar "member"))) (DoExpr (ERecordUpdate (EVar "state") ((fa "importedNames" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "path") (EVar "member"))) (EFieldAccess (EVar "state") "importedNames"))) (fa "scope" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "state") "scope"))) (fa "sessionTypes" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "state") "sessionTypes"))) (fa "sessionMethods" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "state") "sessionMethods"))))))))
(DTypeSig false "importing" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Decl") (TyCon "ReplSession"))))
(DFunDef false "importing" ((PVar "state") (PCon "DUse" PWild (PVar "path") PWild)) (EBlock (DoLet false false (PVar "modulePath") (EApp (EVar "importedModule") (EVar "path"))) (DoLet false false (PVar "bare") (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EVar "UseName") (EListLit (EApp (EVar "joinDot") (EVar "modulePath"))))) (EVar "noDeclLoc"))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "opening") (EVar "state")) (EVar "bare"))) (DoLet false false (PVar "spelled") (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EVar "path")) (EVar "noDeclLoc"))) (DoExpr (EMatch (EVar "path") (arm (PCon "UseGroup" PWild (PVar "members")) () (EApp (EApp (EApp (EVar "fold") (EApp (EVar "bindingMember") (EVar "modulePath"))) (EApp (EApp (EVar "qualifying") (EVar "opened")) (EVar "modulePath"))) (EVar "members"))) (arm (PCon "UseName" (PVar "written")) () (EBlock (DoLet false false (PVar "member") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None")))) (EApp (EVar "singleImportName") (EVar "written")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EApp (EVar "bindingMember") (EVar "modulePath"))) (EApp (EApp (EVar "qualifying") (EVar "opened")) (EVar "modulePath"))) (EApp (EVar "toList") (EVar "member")))))) (arm (PCon "UseWild" PWild) () (EApp (EApp (EVar "qualifying") (EApp (EApp (EVar "opening") (EVar "opened")) (EVar "spelled"))) (EVar "modulePath"))) (arm (PCon "UseAlias" PWild PWild) () (EApp (EApp (EVar "opening") (EVar "opened")) (EVar "spelled")))))))
(DFunDef false "importing" ((PVar "state") PWild) (EVar "state"))
(DTypeSig false "qualifying" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ReplSession"))))
(DFunDef false "qualifying" ((PVar "state") (PVar "path")) (EApp (EApp (EVar "opening") (EVar "state")) (EApp (EApp (EVar "qualifierImport") (EVar "path")) (EVar "noDeclLoc"))))
(DTypeSig false "isImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isImport" ((PCon "DUse" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isImport" (PWild) (EVar "False"))
(DTypeSig true "inputDecls" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "inputDecls" ((PVar "state") (PVar "local")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "methods")) (EApp (EVar "declaredValueSets") (EVar "local"))) (DoLet false true (PVar "add") (ELam ((PVar "grouped")) (ELam ((PVar "name")) (ELam ((PVar "binding")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EVar "grouped") (EBlock (DoLet false false (PVar "origin") (EFieldAccess (EAnnot (EVar "binding") (TyCon "Binding")) "declaredAs")) (DoLet false false (PVar "alias") (EIf (EBinOp "==" (EVar "name") (EVar "origin")) (EVar "None") (EApp (EVar "Some") (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "binding") "owner")) (EListLit (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "origin")) (EVar "False")) (EVar "noDeclLoc")) (EVar "alias")))) (EVar "grouped"))))))))) (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PVar "b") (PVar "acc")) (EApp (EApp (EApp (EVar "add") (EVar "acc")) (EVar "name")) (EVar "b")))) (EVar "omEmpty")) (EFieldAccess (EVar "state") "scope"))) (DoLet false false (PVar "ownTypes") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredTypes") (ELit (LString "")))) (EVar "local"))) (DoLet false false (PVar "ownCtors") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "d"))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredCtors"))) (EVar "ownTypes"))) (DoLet false true (PVar "visible") (ELam ((PVar "name")) (ELam ((PVar "d")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "fst") (EVar "t")) (EVar "name")))) (EVar "ownTypes"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EApp (EVar "elem") (EVar "c")) (EVar "ownCtors")))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredCtors"))))))) (DoLet false false (PVar "typed") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PVar "d") (PVar "acc")) (EIf (EApp (EApp (EVar "visible") (EVar "name")) (EVar "d")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredIn")) (EListLit (EFieldAccess (EVar "d") "declaredMember"))) (EVar "acc")) (EVar "acc")))) (EVar "grouped")) (EFieldAccess (EVar "state") "sessionTypes"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PVar "owner") (PVar "acc")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EVar "acc") (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "owner")) (EListLit (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None")))) (EVar "acc"))))) (EVar "typed")) (EFieldAccess (EVar "state") "sessionMethods"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "owner") (PVar "members") (PVar "ds")) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EListLit (EVar "owner"))) (EVar "members"))) (EVar "noDeclLoc")) (EVar "ds")))) (EListLit)) (EVar "named"))) (DoLet false false (PVar "instances") (EApp (EApp (EVar "map") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EVar "UseName") (EListLit (EVar "owner")))) (EVar "noDeclLoc")))) (EFieldAccess (EVar "state") "sessionInstances"))) (DoLet false false (PVar "ownImports") (EApp (EApp (EVar "filter") (EVar "libraryImport")) (EVar "local"))) (DoLet false false (PVar "ownMembers") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" PWild (PCon "UseGroup" PWild (PVar "members")) PWild) () (EApp (EApp (EVar "map") (EVar "memberName")) (EVar "members"))) (arm PWild () (EListLit))))) (EVar "ownImports"))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "sameImport") (EVar "d"))) (EVar "ownImports"))))) (EFieldAccess (EVar "state") "importedModules"))) (DoLet false false (PVar "carried") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PTuple (PVar "path") (PVar "member")) (PVar "acc")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EApp (EApp (EVar "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "fst") (EVar "t")) (EVar "name")))) (EVar "ownTypes"))) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "ownMembers"))) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EListLit (EVar "member")))) (EVar "noDeclLoc")) (EVar "acc"))))) (EListLit)) (EFieldAccess (EVar "state") "importedNames"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "instances") (EVar "opened")) (EVar "carried")) (EVar "imported")) (EApp (EApp (EVar "map") (EVar "exportValue")) (EVar "local"))))))
(DTypeSig false "exportValue" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "exportValue" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "True")) (EVar "name")) (EVar "ty")) (EVar "loc")))
(DFunDef false "exportValue" ((PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") (PVar "loc") (PVar "id"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "loc")) (EVar "id")))
(DFunDef false "exportValue" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "True")) (EVar "binds")))
(DFunDef false "exportValue" ((PCon "DAttrib" (PVar "attr") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attr")) (EApp (EVar "exportValue") (EVar "d"))))
(DFunDef false "exportValue" ((PAs "d" (PRec "DData" ((rf "dataName" PWild)) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataVis" (EVar "VisPublic")))))
(DFunDef false "exportValue" ((PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeParams" None) (rf "newtypeParamKinds" None) (rf "newtypeCtor" None) (rf "newtypeCtorBinders" None) (rf "newtypeFieldTy" None) (rf "newtypeDerives" None) (rf "newtypeOrigin" None) (rf "newtypeNameLoc" None)) true)) (ERecordCreate "DData" ((fa "dataVis" (EVar "VisPublic")) (fa "dataName" (EVar "newtypeName")) (fa "dataParams" (EVar "newtypeParams")) (fa "dataParamKinds" (EVar "newtypeParamKinds")) (fa "dataCtors" (EListLit (EApp (EApp (EVar "Variant") (EVar "newtypeCtor")) (EApp (EVar "ConPos") (EListLit (EVar "newtypeFieldTy")))))) (fa "dataCtorBinders" (EListLit (EVar "newtypeCtorBinders"))) (fa "dataDerives" (EVar "newtypeDerives")) (fa "dataOrigin" (EVar "newtypeOrigin")) (fa "dataExtern" (EVar "False")) (fa "dataNameLoc" (EVar "newtypeNameLoc")) (fa "dataCtorLocs" (EListLit (EVar "newtypeNameLoc"))))))
(DFunDef false "exportValue" ((PAs "d" (PRec "DTypeAlias" ((rf "tyAliasName" PWild)) false))) (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasPub" (EVar "True")))))
(DFunDef false "exportValue" ((PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" PWild)) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "pub" (EVar "True")))))
(DFunDef false "exportValue" ((PAs "d" (PRec "DImpl" ((rf "implOrigin" PWild)) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "pub" (EVar "True")))))
(DFunDef false "exportValue" ((PCon "DEffect" PWild (PVar "name") (PVar "domain") (PVar "axes") (PVar "origin") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DEffect") (EVar "True")) (EVar "name")) (EVar "domain")) (EVar "axes")) (EVar "origin")) (EVar "loc")))
(DFunDef false "exportValue" ((PAs "d" (POr (PCon "DExtern" PWild) (PCon "DUse" PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild)))) (EVar "d"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EvEntry" true) (mem "EvId" true) (mem "EvTable" false) (mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "Pat" true) (mem "Loc" false) (mem "UsePath" true) (mem "UseMember" true) (mem "DataVis" true) (mem "Variant" true) (mem "ConPayload" true) (mem "IfaceMethod" true) (mem "noDeclLoc" false) (mem "noBinderId" false) (mem "variantName" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "importedModule" false) (mem "qualifierImport" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" true) (mem "ResError" false) (mem "ResolvedModule" false) (mem "ResolvedProgram" false) (mem "assembleResolved" false) (mem "resolveModuleIn" false) (mem "resolvedModuleErrors" false) (mem "resolvedExports" false) (mem "stampDeclOrigins" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" false) (mem "singleImportName" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "freshModuleSerial" false) (mem "moduleSourceKey" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredValueSets" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "encodeObject" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedBinding" true) (mem "LinkedInstance" false) (mem "LinkedRows" false) (mem "linkedRowsOf" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinDot" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangledName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true) (mem "CheckedProgram" false) (mem "CompletedMains" false) (mem "emptyCompletedMains" false) (mem "saveMainType" false) (mem "liveCells" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "StepKeys" true))))
(DUse false (UseAlias ("map") "M"))
(DData Private "Binding" () ((variant "Binding" (ConNamed (field "owner" (TyCon "String")) (field "symbol" (TyCon "String")) (field "declaredAs" (TyCon "String")) (field "scheme" (TyCon "PubScheme")) (field "savedValue" (TyCon "VmValue"))))) ())
(DData Private "Declared" () ((variant "Declared" (ConNamed (field "declaredIn" (TyCon "String")) (field "declaredMember" (TyCon "UseMember")) (field "declaredCtors" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "LibraryModule" () ((variant "LibraryModule" (ConNamed (field "libraryId" (TyCon "String")) (field "libraryPath" (TyCon "String")) (field "librarySource" (TyCon "String")) (field "libraryDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "libraryLinked" (TyCon "Bool"))))) ())
(DData Private "History" () ((variant "History" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "terminal" (TyCon "ResolvedModule")) (field "known" (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))) (field "past" (TyApp (TyCon "List") (TyCon "ResolvedModule"))) (field "codeUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "keys" (TyApp (TyCon "List") (TyCon "String"))) (field "evidence" (TyCon "EvTable"))))) ())
(DData Abstract "ReplSession" () ((variant "ReplSession" (ConNamed (field "machine" (TyCon "VmSession")) (field "symbols" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "scope" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "history" (TyCon "History")) (field "completed" (TyCon "CompletedMains")) (field "beforeResult" (TyApp (TyCon "Option") (TyCon "ReplSession"))) (field "sessionTypes" (TyApp (TyCon "OrdMap") (TyCon "Declared"))) (field "sessionMethods" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sessionInstances" (TyApp (TyCon "List") (TyCon "String"))) (field "linkedInstances" (TyApp (TyCon "List") (TyCon "LinkedInstance"))) (field "typeIdentity" (TyApp (TyCon "Option") (TyCon "PackageIdentity"))) (field "sessionLibraries" (TyApp (TyCon "List") (TyCon "String"))) (field "importedNames" (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "UseMember")))) (field "importedModules" (TyApp (TyCon "List") (TyCon "Decl"))) (field "sourceModules" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "openSession" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession"))))))
(DFunDef false "openSession" ((PVar "walk") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmOpenSession") (EVar "args"))) (ELam ((PVar "machine")) (ELet false (PVar "end") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "walk")) (EVar "None")) (EVar "omEmpty")) (ELit (LString "@repl-check"))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplSession") (EVar "machine")) (EVar "omEmpty")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "History") (EVar "walk")) (EVar "end")) (EVar "omEmpty")) (EListLit)) (EListLit)) (EListLit)) (EListLit))) (EVar "emptyCompletedMains")) (EVar "None")) (EVar "omEmpty")) (EVar "omEmpty")) (EListLit)) (EListLit)) (EVar "None")) (EListLit)) (EVar "omEmpty")) (EListLit)) (EListLit)))))))
(DData Abstract "ReplInput" () ((variant "ReplInput" (ConNamed (field "prior" (TyCon "ReplSession")) (field "owner" (TyCon "String")) (field "unit" (TyCon "ResolvedModule")) (field "codeDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "source" (TyCon "String")) (field "expressionOnly" (TyCon "Bool")) (field "elaborated" (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "EvTable"))))))) ())
(DTypeSig true "prepareInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput"))))))
(DFunDef false "prepareInput" ((PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PTuple (PVar "values") PWild) (EApp (EVar "declaredValueSets") (EVar "parsed"))) (DoLet false false (PVar "decls") (EIf (EApp (EApp (EVar "omHasKey") (ELit (LString "main"))) (EVar "values")) (EVar "parsed") (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "noDeclLoc")) (EVar "noBinderId")) (EVar "parsed")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "False")) (EVar "state")) (EVar "source")) (EVar "decls")))))
(DTypeSig false "resultName" (TyCon "String"))
(DFunDef false "resultName" () (ELit (LString "$replValue")))
(DTypeSig true "prepareExpression" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepareExpression" ((PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EBlock (DoLet false false (PVar "compute") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "resultName")) (EListLit (EApp (EVar "PLit") (EVar "LUnit")))) (EVar "body")) (EVar "site")) (EVar "noBinderId"))) (DoLet false false (PVar "enter") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (ELit (LString "main"))) (EListLit)) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "ELoc") (EVar "site")) (EApp (EVar "EVar") (EVar "resultName")))) (EApp (EVar "ELit") (EVar "LUnit")))) (EVar "site")) (EVar "noBinderId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "True")) (EVar "state")) (EVar "source")) (EListLit (EVar "compute") (EVar "enter"))))))
(DTypeSig true "prepareQuery" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepareQuery" ((PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EBlock (DoLet false false (PVar "compute") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "resultName")) (EListLit (EApp (EVar "PLit") (EVar "LUnit")))) (EVar "body")) (EVar "site")) (EVar "noBinderId"))) (DoLet false false (PVar "enter") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "site")) (EVar "noBinderId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "True")) (EVar "state")) (EVar "source")) (EListLit (EVar "compute") (EVar "enter"))))))
(DTypeSig false "prepare" (TyFun (TyCon "Bool") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepare" ((PVar "expressionOnly") (PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoLet false false (PVar "owner") (EBinOp "++" (ELit (LString "@repl")) (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit))))) (DoLet false false (PVar "aliases") (EApp (EApp (EMethodRef "filter") (EVar "aliasImport")) (EFieldAccess (EVar "state") "importedModules"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EBinOp "++" (EVar "aliases") (EVar "parsed")))) (DoLet false false (PVar "local") (EApp (EApp (EVar "inputDecls") (EVar "state")) (EVar "own"))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EFieldAccess (EVar "h") "walk")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EVar "owner")) (EVar "local"))) (DoExpr (EMatch (EApp (EVar "resolvedModuleErrors") (EVar "m")) (arm (PList) () (EBlock (DoLet false false (PVar "surface") (EIf (EApp (EApp (EDictApp "all") (EVar "definesOnlyValues")) (EVar "own")) (EApp (EApp (EMethodRef "map") (EVar "exportValue")) (EVar "own")) (EVar "local"))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplInput") (EVar "state")) (EVar "owner")) (EVar "m")) (EVar "surface")) (EVar "source")) (EVar "expressionOnly")) (EVar "None")))))) (arm (PVar "errors") () (EApp (EVar "Err") (EVar "errors")))))))
(DTypeSig false "definesOnlyValues" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "definesOnlyValues" ((POr (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DLetGroup" PWild PWild))) (EVar "True"))
(DFunDef false "definesOnlyValues" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definesOnlyValues") (EVar "d")))
(DFunDef false "definesOnlyValues" (PWild) (EVar "False"))
(DTypeSig true "inputCodeUnits" (TyFun (TyCon "ReplInput") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "inputCodeUnits" ((PVar "input") (PVar "current")) (EApp (EVar "reverse") (EBinOp "::" (ETuple (EFieldAccess (EVar "input") "owner") (EVar "current")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "codeUnits"))))
(DTypeSig true "checkedAs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "EvTable") (TyFun (TyCon "ReplInput") (TyCon "ReplInput")))))
(DFunDef false "checkedAs" ((PVar "current") (PVar "evidence") (PVar "input")) (EIf (EApp (EApp (EDictApp "all") (EVar "definesOnlyValues")) (EFieldAccess (EVar "input") "codeDecls")) (EVar "input") (EBlock (DoLet false false (PVar "kept") (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "inputMethods") (EVar "input"))) (EListLit) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "evidenceOwner") (EVar "e")) (EFieldAccess (EVar "input") "owner")))) (EVar "evidence")))) (DoExpr (ERecordUpdate (EVar "input") ((fa "elaborated" (EApp (EVar "Some") (ETuple (EVar "current") (EVar "kept"))))))))))
(DTypeSig true "inputEvidence" (TyFun (TyCon "ReplInput") (TyFun (TyCon "EvTable") (TyCon "EvTable"))))
(DFunDef false "inputEvidence" ((PVar "input") (PVar "checked")) (EBlock (DoLet false false (PVar "kept") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "evidence")) (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "evidenceOwner")) (EVar "kept"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "evidenceOwner") (EVar "e"))) (EVar "owners"))))) (EVar "checked"))))))
(DTypeSig false "evidenceOwner" (TyFun (TyCon "EvEntry") (TyCon "String")))
(DFunDef false "evidenceOwner" ((PCon "EvEntry" (PCon "EvId" (PVar "m") PWild) PWild)) (EVar "m"))
(DTypeSig false "appendInput" (TyFun (TyCon "ReplInput") (TyFun (TyCon "History") (TyCon "History"))))
(DFunDef false "appendInput" ((PVar "input") (PVar "h")) (EBlock (DoLet false false (PVar "known") (EMatch (EApp (EVar "resolvedExports") (EFieldAccess (EVar "input") "unit")) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "input") "owner")) (EVar "exports")) (EFieldAccess (EVar "h") "known"))) (arm (PCon "None") () (EFieldAccess (EVar "h") "known")))) (DoExpr (ERecordUpdate (EVar "h") ((fa "known" (EVar "known")) (fa "past" (EBinOp "::" (EFieldAccess (EVar "input") "unit") (EFieldAccess (EVar "h") "past"))) (fa "codeUnits" (EBinOp "::" (ETuple (EFieldAccess (EVar "input") "owner") (EApp (EApp (EVar "stampDeclOrigins") (EFieldAccess (EVar "input") "owner")) (EApp (EApp (EApp (EVar "option") (EFieldAccess (EVar "input") "codeDecls")) (EVar "fst")) (EFieldAccess (EVar "input") "elaborated")))) (EFieldAccess (EVar "h") "codeUnits"))) (fa "keys" (EBinOp "::" (EFieldAccess (EVar "input") "source") (EFieldAccess (EVar "h") "keys"))) (fa "evidence" (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "snd")) (EFieldAccess (EVar "input") "elaborated")) (EFieldAccess (EVar "h") "evidence"))))))))
(DTypeSig true "inputOwner" (TyFun (TyCon "ReplInput") (TyCon "String")))
(DFunDef false "inputOwner" ((PVar "input")) (EFieldAccess (EVar "input") "owner"))
(DTypeSig true "inputLibraries" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "inputLibraries" ((PVar "input")) (EFieldAccess (EFieldAccess (EVar "input") "prior") "sessionLibraries"))
(DTypeSig true "inputIncrements" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "inputIncrements" ((PVar "input")) (EBlock (DoLet false false (PVar "state") (EFieldAccess (EVar "input") "prior")) (DoExpr (EBinOp "::" (EFieldAccess (EVar "input") "owner") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "mid")) (EFieldAccess (EVar "state") "sessionLibraries"))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "mid")) (EFieldAccess (EVar "state") "sourceModules")))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EFieldAccess (EVar "state") "history") "codeUnits")))))))
(DTypeSig true "inputCompiled" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "inputCompiled" ((PVar "input")) (EBinOp "++" (EApp (EVar "inputIncrements") (EVar "input")) (EFieldAccess (EFieldAccess (EVar "input") "prior") "sourceModules")))
(DTypeSig true "holdsModule" (TyFun (TyCon "String") (TyFun (TyCon "ReplSession") (TyCon "Bool"))))
(DFunDef false "holdsModule" ((PVar "mid") (PVar "state")) (EApp (EApp (EDictApp "elem") (EVar "mid")) (EFieldAccess (EVar "state") "sourceModules")))
(DTypeSig false "compilationKey" (TyFun (TyCon "LibraryModule") (TyCon "String")))
(DFunDef false "compilationKey" ((PVar "m")) (EApp (EApp (EApp (EVar "moduleSourceKey") (EFieldAccess (EVar "m") "libraryId")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "m") "libraryPath"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit))))) (ELit (LString "")))) (EFieldAccess (EVar "m") "librarySource")))
(DTypeSig true "prepareModule" (TyFun (TyCon "ReplSession") (TyFun (TyCon "LibraryModule") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))
(DFunDef false "prepareModule" ((PVar "state") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoLet false false (PTuple (PVar "values") PWild) (EApp (EVar "declaredValueSets") (EFieldAccess (EVar "m") "libraryDecls"))) (DoLet false false (PVar "entered") (EIf (EApp (EApp (EVar "omHasKey") (ELit (LString "main"))) (EVar "values")) (EFieldAccess (EVar "m") "libraryDecls") (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "noDeclLoc")) (EVar "noBinderId")) (EFieldAccess (EVar "m") "libraryDecls")))) (DoLet false false (PVar "decls") (EApp (EApp (EVar "desugarIn") (EFieldAccess (EVar "m") "libraryId")) (EVar "entered"))) (DoLet false false (PVar "unit") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EFieldAccess (EVar "h") "walk")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EFieldAccess (EVar "m") "libraryId")) (EVar "decls"))) (DoExpr (EMatch (EApp (EVar "resolvedModuleErrors") (EVar "unit")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplInput") (EVar "state")) (EFieldAccess (EVar "m") "libraryId")) (EVar "unit")) (EVar "decls")) (EApp (EVar "compilationKey") (EVar "m"))) (EVar "False")) (EVar "None")))) (arm (PVar "errors") () (EApp (EVar "Err") (EVar "errors")))))))
(DTypeSig true "withLibraries" (TyFun (TyApp (TyCon "List") (TyCon "LibraryModule")) (TyFun (TyCon "ReplSession") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplSession")))))
(DFunDef false "withLibraries" ((PList) (PVar "state")) (EApp (EVar "Ok") (EVar "state")))
(DFunDef false "withLibraries" ((PCons (PVar "m") (PVar "rest")) (PVar "state")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "m") "libraryId")) (EFieldAccess (EVar "state") "sessionLibraries")) (EApp (EApp (EVar "withLibraries") (EVar "rest")) (EVar "state")) (EBlock (DoLet false false (PVar "decls") (EApp (EApp (EVar "stampDeclOrigins") (EFieldAccess (EVar "m") "libraryId")) (EApp (EApp (EVar "desugarIn") (EFieldAccess (EVar "m") "libraryId")) (EFieldAccess (EVar "m") "libraryDecls")))) (DoLet false false (PVar "trusting") (ERecordUpdate (EFieldAccess (EVar "h") "walk") ((fa "rwAllowInternal" (EVar "True"))))) (DoLet false false (PVar "unit") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "trusting")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EFieldAccess (EVar "m") "libraryId")) (EVar "decls"))) (DoExpr (EMatch (ETuple (EApp (EVar "resolvedModuleErrors") (EVar "unit")) (EApp (EVar "resolvedExports") (EVar "unit"))) (arm (PTuple (PList) (PCon "Some" (PVar "exports"))) () (EApp (EApp (EVar "withLibraries") (EVar "rest")) (ERecordUpdate (EVar "state") ((fa "history" (ERecordUpdate (EVar "h") ((fa "known" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "libraryId")) (EVar "exports")) (EFieldAccess (EVar "h") "known"))) (fa "past" (EBinOp "::" (EVar "unit") (EFieldAccess (EVar "h") "past"))) (fa "codeUnits" (EBinOp "::" (ETuple (EFieldAccess (EVar "m") "libraryId") (EVar "decls")) (EFieldAccess (EVar "h") "codeUnits"))) (fa "keys" (EBinOp "::" (EApp (EApp (EApp (EVar "moduleSourceKey") (EFieldAccess (EVar "m") "libraryId")) (EFieldAccess (EVar "m") "libraryPath")) (EFieldAccess (EVar "m") "librarySource")) (EFieldAccess (EVar "h") "keys")))))) (fa "sessionLibraries" (EBinOp "::" (EFieldAccess (EVar "m") "libraryId") (EFieldAccess (EVar "state") "sessionLibraries"))))))) (arm (PTuple (PVar "errors") PWild) () (EApp (EVar "Err") (EVar "errors"))))))))))
(DTypeSig true "inputProgram" (TyFun (TyCon "ReplInput") (TyCon "ResolvedProgram")))
(DFunDef false "inputProgram" ((PVar "input")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EFieldAccess (EVar "input") "prior") "history")) (DoExpr (EApp (EApp (EVar "assembleResolved") (EFieldAccess (EVar "h") "walk")) (EApp (EVar "reverse") (EBinOp "::" (EFieldAccess (EVar "h") "terminal") (EBinOp "::" (EFieldAccess (EVar "input") "unit") (EFieldAccess (EVar "h") "past"))))))))
(DTypeSig true "inputSteps" (TyFun (TyCon "ReplInput") (TyCon "StepKeys")))
(DFunDef false "inputSteps" ((PVar "input")) (EBlock (DoLet false false (PVar "current") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "input") "source")))) (DoExpr (EApp (EApp (EVar "RecordingWithValues") (EApp (EVar "reverse") (EBinOp "::" (EVar "None") (EBinOp "::" (EVar "current") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "keys")))))) (EFieldAccess (EFieldAccess (EVar "input") "prior") "completed")))))
(DTypeSig true "bindingScheme" (TyFun (TyCon "String") (TyFun (TyCon "ReplSession") (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "bindingScheme" ((PVar "name") (PVar "state")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "scheme"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "scope"))))
(DTypeSig true "sessionRows" (TyFun (TyCon "ReplSession") (TyCon "LinkedRows")))
(DFunDef false "sessionRows" ((PVar "state")) (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EVar "LinkedBinding") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "symbol")) (EFieldAccess (EVar "b") "owner")) (ELit (LInt 0))) (EApp (EMethodRef "length") (EFieldAccess (EFieldAccess (EVar "b") "scheme") "psContext"))))) (EApp (EVar "M.values") (EFieldAccess (EVar "state") "symbols")))) (EFieldAccess (EVar "state") "linkedInstances")) (EListLit)))
(DTypeSig true "sessionTypeIdentity" (TyFun (TyCon "ReplSession") (TyApp (TyCon "Option") (TyCon "PackageIdentity"))))
(DFunDef false "sessionTypeIdentity" ((PVar "state")) (EFieldAccess (EVar "state") "typeIdentity"))
(DTypeSig true "linkedWith" (TyFun (TyApp (TyCon "List") (TyCon "LinkedInstance")) (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "ReplSession") (TyCon "ReplSession")))))
(DFunDef false "linkedWith" ((PVar "instances") (PVar "identity") (PVar "state")) (ERecordUpdate (EVar "state") ((fa "linkedInstances" (EBinOp "++" (EFieldAccess (EVar "state") "linkedInstances") (EVar "instances"))) (fa "typeIdentity" (EApp (EVar "Some") (EVar "identity"))))))
(DTypeSig true "loadInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "BytecodeObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram"))))))
(DFunDef false "loadInput" ((PVar "state") (PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EApp (EVar "vmLoadInput") (EFieldAccess (EVar "state") "machine")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "inputBinding") (EVar "state"))) (EFieldAccess (EVar "object") "references")))))))
(DTypeSig false "inputBinding" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Reference") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "VmValue"))))))
(DFunDef false "inputBinding" ((PVar "state") (PCon "GlobalImport" (PVar "owner") (PVar "name"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "symbols")) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "owner") (EVar "owner")))) (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name") (EFieldAccess (EVar "b") "savedValue")))) (arm PWild () (EVar "None"))))
(DFunDef false "inputBinding" (PWild PWild) (EVar "None"))
(DTypeSig false "checkInputOwner" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkInputOwner" ((PVar "input") (PVar "object")) (EIf (EBinOp "==" (EFieldAccess (EVar "object") "moduleName") (EFieldAccess (EVar "input") "owner")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "compiled object belongs to a different REPL input")))))
(DTypeSig true "acceptDeclarations" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))))
(DFunDef false "acceptDeclarations" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EApp (EVar "Err") (ELit (LString "expected REPL declarations"))) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "savedBindings") (EVar "input")) (EVar "object")) (EApp (EApp (EVar "valueNames") (EVar "input")) (EVar "names")))) (ELam ((PVar "saved")) (EApp (EVar "Ok") (EApp (EApp (EApp (EMethodRef "fold") (EVar "install")) (EApp (EApp (EApp (EVar "declaring") (EVar "owner")) (EFieldAccess (EVar "input") "codeDecls")) (ERecordUpdate (EVar "state") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "state") "history"))) (fa "beforeResult" (EVar "None")))))) (EVar "saved"))))))))))))
(DTypeSig true "acceptModule" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))))
(DFunDef false "acceptModule" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (ELet false (PVar "refs") (EApp (EVar "definedReferences") (EVar "object")) (ELet false (PVar "bound") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "name"))) (EVar "refs")))) (EApp (EApp (EVar "valueNames") (EVar "input")) (EVar "names"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "savedBindings") (EVar "input")) (EVar "object")) (EVar "bound"))) (ELam ((PVar "saved")) (EApp (EVar "Ok") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple PWild (PVar "b"))) (ELet false PWild (EAnnot (EVar "acc") (TyCon "ReplSession")) (ERecordUpdate (EVar "acc") ((fa "symbols" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "symbol")) (EVar "b")) (EFieldAccess (EVar "acc") "symbols")))))))) (ERecordUpdate (EVar "state") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "state") "history"))) (fa "beforeResult" (EVar "None")) (fa "sourceModules" (EBinOp "::" (EVar "owner") (EFieldAccess (EVar "state") "sourceModules")))))) (EVar "saved"))))))))))))
(DTypeSig false "valueNames" (TyFun (TyCon "ReplInput") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))))))
(DFunDef false "valueNames" ((PVar "input") (PVar "names")) (EBlock (DoLet false false (PVar "methods") (EApp (EVar "inputMethods") (EVar "input"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "methods"))))) (EVar "names")))))
(DTypeSig true "inputMethods" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "inputMethods" ((PVar "input")) (EApp (EApp (EDictApp "flatMap") (EVar "declaredMethods")) (EFieldAccess (EVar "input") "codeDecls")))
(DTypeSig false "definedReferences" (TyFun (TyCon "BytecodeObject") (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "definedReferences" ((PVar "object")) (EBlock (DoLet false false (PVar "functions") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "object") "functions"))) (DoLet false true (PVar "index") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "i") (PVar "ref"))) (EMatch (EVar "ref") (arm (PCon "GlobalDefinition" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "i")) (EVar "acc"))) (arm (PCon "BytecodeFunction" (PVar "target")) () (EMatch (EApp (EApp (EVar "A.get") (EVar "target")) (EVar "functions")) (arm (PCon "Some" (PVar "f")) ((GBool (EBinOp "&&" (EBinOp ">" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "argumentCount") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "f") "name")) (EVar "i")) (EVar "acc"))) (arm PWild () (EVar "acc")))) (arm PWild () (EVar "acc")))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "index")) (EVar "omEmpty")) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "references"))))))
(DTypeSig false "savedBindings" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Binding")))))))))
(DFunDef false "savedBindings" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "refs") (EApp (EVar "definedReferences") (EVar "object")) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EVar "refs")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "no VM binding for ")) (EVar "name")))) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "liveCells") (EVar "name")) (EVar "scheme")))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "add a type annotation for '")) (EVar "name")) (ELit (LString "' before saving it"))))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Ok") (ETuple (EVar "name") (EVar "symbol") (EVar "scheme") (EVar "i"))))))))) (EVar "names"))) (ELam ((PVar "exports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EFieldAccess (EVar "input") "prior")) (EVar "object"))) (ELam ((PVar "program")) (ELet false (PVar "read") (ELam ((PTuple (PVar "name") (PVar "symbol") (PVar "scheme") (PVar "i"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmReadBinding") (EVar "program")) (EVar "i"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EVar "symbol")) (EVar "name")) (EVar "scheme")) (EVar "value"))))))) (EApp (EApp (EMethodRef "traverse") (EVar "read")) (EVar "exports"))))))))))
(DTypeSig true "acceptExpression" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyCon "CheckedProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "ReplSession") (TyCon "VmValue"))))))))
(DFunDef false "acceptExpression" ((PVar "input") (PVar "object") (PVar "checked")) (ELet false (PVar "owner") (EFieldAccess (EVar "input") "owner") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "expected a single REPL expression"))))) (ELam (PWild) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (ELet false (PVar "base") (EApp (EApp (EVar "optionOr") (EVar "state")) (EFieldAccess (EVar "state") "beforeResult")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "saveMainType") (EVar "owner")) (EVar "resultName")) (EVar "checked")) (EFieldAccess (EVar "base") "completed"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "stored") (PVar "completed")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "expressionEntry") (EVar "object"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EVar "state")) (EVar "object"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmRunValue") (EVar "program")) (EVar "entry"))) (ELam ((PVar "value")) (ELet false (PVar "binding") (EApp (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "resultName"))) (EVar "resultName")) (EVar "stored")) (EVar "value")) (ELet false (PVar "next") (ERecordUpdate (EVar "base") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "base") "history"))) (fa "beforeResult" (EApp (EVar "Some") (EVar "base"))) (fa "completed" (EVar "completed")))) (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "install") (EVar "next")) (ETuple (ELit (LString "it")) (EVar "binding"))) (EVar "value")))))))))))))))))))))))
(DTypeSig false "expressionEntry" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "expressionEntry" ((PVar "object")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "f"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "name") (ELit (LString "main"))) (EBinOp "==" (EFieldAccess (EVar "f") "argumentCount") (ELit (LInt 0)))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "functions"))) (arm (PList (PTuple (PVar "i") PWild)) () (EApp (EVar "Ok") (EVar "i"))) (arm PWild () (EApp (EVar "Err") (ELit (LString "missing unique nullary expression entry"))))))
(DTypeSig true "expressionScheme" (TyFun (TyCon "ReplInput") (TyFun (TyCon "CheckedProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PubScheme")))))
(DFunDef false "expressionScheme" ((PVar "input") (PVar "checked")) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "input") "prior")) (EFieldAccess (EFieldAccess (EVar "input") "prior") "beforeResult"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "saveMainType") (EFieldAccess (EVar "input") "owner")) (EVar "resultName")) (EVar "checked")) (EFieldAccess (EVar "base") "completed"))))))
(DTypeSig true "runExpression" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmValue"))))))
(DFunDef false "runExpression" ((PVar "input") (PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "expressionEntry") (EVar "object"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EFieldAccess (EVar "input") "prior")) (EVar "object"))) (ELam ((PVar "program")) (EApp (EApp (EVar "vmRunValue") (EVar "program")) (EVar "entry")))))))))
(DTypeSig true "resultOnly" (TyFun (TyCon "ReplSession") (TyCon "ReplSession")))
(DFunDef false "resultOnly" ((PVar "state")) (ERecordUpdate (EVar "state") ((fa "scope" (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "it"))) (EFieldAccess (EVar "state") "scope")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EApp (EVar "omInsert") (ELit (LString "it"))) (EVar "b")) (EVar "omEmpty"))) (arm (PCon "None") () (EVar "omEmpty")))) (fa "importedNames" (EVar "omEmpty")) (fa "importedModules" (EApp (EApp (EMethodRef "filter") (EVar "bareImport")) (EFieldAccess (EVar "state") "importedModules"))))))
(DTypeSig false "aliasImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "aliasImport" ((PCon "DUse" PWild (PCon "UseAlias" PWild PWild) PWild)) (EVar "True"))
(DFunDef false "aliasImport" (PWild) (EVar "False"))
(DTypeSig false "bareImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bareImport" ((PCon "DUse" PWild (PCon "UseName" PWild) PWild)) (EVar "True"))
(DFunDef false "bareImport" (PWild) (EVar "False"))
(DTypeSig true "sessionBindings" (TyFun (TyCon "ReplSession") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))))
(DFunDef false "sessionBindings" ((PVar "state")) (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PVar "b") (PVar "acc")) (EBinOp "::" (ETuple (EVar "name") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "scheme")) (EVar "acc")))) (EListLit)) (EFieldAccess (EVar "state") "scope")))
(DTypeSig false "install" (TyFun (TyCon "ReplSession") (TyFun (TyTuple (TyCon "String") (TyCon "Binding")) (TyCon "ReplSession"))))
(DFunDef false "install" ((PVar "current") (PTuple (PVar "name") (PVar "b"))) (ERecordUpdate (EVar "current") ((fa "symbols" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "symbol")) (EVar "b")) (EFieldAccess (EVar "current") "symbols"))) (fa "scope" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "b")) (EFieldAccess (EVar "current") "scope"))) (fa "sessionMethods" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "current") "sessionMethods"))) (fa "importedNames" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "current") "importedNames"))))))
(DTypeSig false "declaredTypes" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Declared"))))))
(DFunDef false "declaredTypes" ((PVar "owner") (PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataCtors" (PVar "variants"))) false)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "True")) (EVar "noDeclLoc")) (EVar "None"))) (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "variants"))))))
(DFunDef false "declaredTypes" ((PVar "owner") (PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeCtor" (PVar "ctor"))) false)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "True")) (EVar "noDeclLoc")) (EVar "None"))) (EListLit (EVar "ctor"))))))
(DFunDef false "declaredTypes" ((PVar "owner") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name"))) false)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None"))) (EListLit)))))
(DFunDef false "declaredTypes" ((PVar "owner") (PRec "DInterface" ((rf "name" (PVar "name"))) true)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None"))) (EListLit)))))
(DFunDef false "declaredTypes" ((PVar "owner") (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild)) (EListLit (ETuple (EVar "name") (EApp (EApp (EApp (EVar "Declared") (EVar "owner")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None"))) (EListLit)))))
(DFunDef false "declaredTypes" ((PVar "owner") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declaredTypes") (EVar "owner")) (EVar "d")))
(DFunDef false "declaredTypes" (PWild PWild) (EListLit))
(DTypeSig false "declaredMethods" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredMethods" ((PRec "DInterface" ((rf "methods" (PVar "ms"))) true)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "IfaceMethod" (PVar "name") PWild PWild PWild)) (EVar "name"))) (EVar "ms")))
(DFunDef false "declaredMethods" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declaredMethods") (EVar "d")))
(DFunDef false "declaredMethods" (PWild) (EListLit))
(DTypeSig false "declaring" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ReplSession") (TyCon "ReplSession")))))
(DFunDef false "declaring" ((PVar "owner") (PVar "decls") (PVar "before")) (EBlock (DoLet false false (PVar "state") (EApp (EApp (EApp (EMethodRef "fold") (EVar "importing")) (EVar "before")) (EApp (EApp (EMethodRef "filter") (EVar "libraryImport")) (EVar "decls")))) (DoLet false false (PVar "types") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredTypes") (EVar "owner"))) (EVar "decls"))) (DoLet false false (PVar "methods") (EApp (EApp (EDictApp "flatMap") (EVar "declaredMethods")) (EVar "decls"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EVar "definesOnlyValues")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isImport") (EVar "d"))))) (EVar "decls"))) (EVar "state") (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "d"))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredCtors"))) (EVar "types"))) (DoLet false false (PVar "standing") (EApp (EApp (EVar "M.filterWithKey") (ELam (PWild (PVar "d")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EApp (EDictApp "elem") (EVar "c")) (EVar "ctors")))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredCtors"))))) (EFieldAccess (EVar "state") "sessionTypes"))) (DoExpr (ERecordUpdate (EVar "state") ((fa "sessionTypes" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "d"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "d")) (EVar "acc")))) (EVar "standing")) (EVar "types"))) (fa "sessionMethods" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "owner")) (EVar "acc")))) (EFieldAccess (EVar "state") "sessionMethods")) (EVar "methods"))) (fa "scope" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EVar "acc")))) (EFieldAccess (EVar "state") "scope")) (EVar "methods"))) (fa "sessionInstances" (EBinOp "++" (EFieldAccess (EVar "state") "sessionInstances") (EListLit (EVar "owner")))) (fa "importedNames" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "name")) (EApp (EApp (EVar "omDelete") (EVar "name")) (EVar "acc")))) (EFieldAccess (EVar "state") "importedNames")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "types")) (EVar "methods"))))))))))))
(DTypeSig false "libraryImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "libraryImport" ((PCon "DUse" PWild (PVar "path") PWild)) (EMatch (EApp (EVar "importedModule") (EVar "path")) (arm (PList (PVar "owner")) () (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "owner")))) (arm PWild () (EVar "True"))))
(DFunDef false "libraryImport" (PWild) (EVar "False"))
(DTypeSig false "memberName" (TyFun (TyCon "UseMember") (TyCon "String")))
(DFunDef false "memberName" ((PCon "UseMember" (PVar "origin") PWild PWild (PVar "alias"))) (EApp (EApp (EVar "optionOr") (EVar "origin")) (EVar "alias")))
(DTypeSig false "sameImport" (TyFun (TyCon "Decl") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "sameImport" ((PCon "DUse" PWild (PCon "UseName" (PVar "a")) PWild) (PCon "DUse" PWild (PCon "UseName" (PVar "b")) PWild)) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "sameImport" ((PCon "DUse" PWild (PCon "UseWild" (PVar "a")) PWild) (PCon "DUse" PWild (PCon "UseWild" (PVar "b")) PWild)) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "sameImport" ((PCon "DUse" PWild (PCon "UseAlias" (PVar "a") (PVar "x")) PWild) (PCon "DUse" PWild (PCon "UseAlias" (PVar "b") (PVar "y")) PWild)) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EVar "x") (EVar "y"))))
(DFunDef false "sameImport" (PWild PWild) (EVar "False"))
(DTypeSig false "opening" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Decl") (TyCon "ReplSession"))))
(DFunDef false "opening" ((PVar "state") (PVar "decl")) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "sameImport") (EVar "decl"))) (EFieldAccess (EVar "state") "importedModules")) (EVar "state") (ERecordUpdate (EVar "state") ((fa "importedModules" (EBinOp "++" (EFieldAccess (EVar "state") "importedModules") (EListLit (EVar "decl"))))))))
(DTypeSig false "bindingMember" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ReplSession") (TyFun (TyCon "UseMember") (TyCon "ReplSession")))))
(DFunDef false "bindingMember" ((PVar "path") (PVar "state") (PVar "member")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "memberName") (EVar "member"))) (DoExpr (ERecordUpdate (EVar "state") ((fa "importedNames" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "path") (EVar "member"))) (EFieldAccess (EVar "state") "importedNames"))) (fa "scope" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "state") "scope"))) (fa "sessionTypes" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "state") "sessionTypes"))) (fa "sessionMethods" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "state") "sessionMethods"))))))))
(DTypeSig false "importing" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Decl") (TyCon "ReplSession"))))
(DFunDef false "importing" ((PVar "state") (PCon "DUse" PWild (PVar "path") PWild)) (EBlock (DoLet false false (PVar "modulePath") (EApp (EVar "importedModule") (EVar "path"))) (DoLet false false (PVar "bare") (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EVar "UseName") (EListLit (EApp (EVar "joinDot") (EVar "modulePath"))))) (EVar "noDeclLoc"))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "opening") (EVar "state")) (EVar "bare"))) (DoLet false false (PVar "spelled") (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EVar "path")) (EVar "noDeclLoc"))) (DoExpr (EMatch (EVar "path") (arm (PCon "UseGroup" PWild (PVar "members")) () (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "bindingMember") (EVar "modulePath"))) (EApp (EApp (EVar "qualifying") (EVar "opened")) (EVar "modulePath"))) (EVar "members"))) (arm (PCon "UseName" (PVar "written")) () (EBlock (DoLet false false (PVar "member") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None")))) (EApp (EVar "singleImportName") (EVar "written")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "bindingMember") (EVar "modulePath"))) (EApp (EApp (EVar "qualifying") (EVar "opened")) (EVar "modulePath"))) (EApp (EMethodRef "toList") (EVar "member")))))) (arm (PCon "UseWild" PWild) () (EApp (EApp (EVar "qualifying") (EApp (EApp (EVar "opening") (EVar "opened")) (EVar "spelled"))) (EVar "modulePath"))) (arm (PCon "UseAlias" PWild PWild) () (EApp (EApp (EVar "opening") (EVar "opened")) (EVar "spelled")))))))
(DFunDef false "importing" ((PVar "state") PWild) (EVar "state"))
(DTypeSig false "qualifying" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ReplSession"))))
(DFunDef false "qualifying" ((PVar "state") (PVar "path")) (EApp (EApp (EVar "opening") (EVar "state")) (EApp (EApp (EVar "qualifierImport") (EVar "path")) (EVar "noDeclLoc"))))
(DTypeSig false "isImport" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isImport" ((PCon "DUse" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isImport" (PWild) (EVar "False"))
(DTypeSig true "inputDecls" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "inputDecls" ((PVar "state") (PVar "local")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "methods")) (EApp (EVar "declaredValueSets") (EVar "local"))) (DoLet false true (PVar "add") (ELam ((PVar "grouped")) (ELam ((PVar "name")) (ELam ((PVar "binding")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EVar "grouped") (EBlock (DoLet false false (PVar "origin") (EFieldAccess (EAnnot (EVar "binding") (TyCon "Binding")) "declaredAs")) (DoLet false false (PVar "alias") (EIf (EBinOp "==" (EVar "name") (EVar "origin")) (EVar "None") (EApp (EVar "Some") (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "binding") "owner")) (EListLit (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "origin")) (EVar "False")) (EVar "noDeclLoc")) (EVar "alias")))) (EVar "grouped"))))))))) (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PVar "b") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "add") (EVar "acc")) (EVar "name")) (EVar "b")))) (EVar "omEmpty")) (EFieldAccess (EVar "state") "scope"))) (DoLet false false (PVar "ownTypes") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredTypes") (ELit (LString "")))) (EVar "local"))) (DoLet false false (PVar "ownCtors") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "d"))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredCtors"))) (EVar "ownTypes"))) (DoLet false true (PVar "visible") (ELam ((PVar "name")) (ELam ((PVar "d")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "fst") (EVar "t")) (EVar "name")))) (EVar "ownTypes"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EApp (EDictApp "elem") (EVar "c")) (EVar "ownCtors")))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredCtors"))))))) (DoLet false false (PVar "typed") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PVar "d") (PVar "acc")) (EIf (EApp (EApp (EVar "visible") (EVar "name")) (EVar "d")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EAnnot (EVar "d") (TyCon "Declared")) "declaredIn")) (EListLit (EFieldAccess (EVar "d") "declaredMember"))) (EVar "acc")) (EVar "acc")))) (EVar "grouped")) (EFieldAccess (EVar "state") "sessionTypes"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PVar "owner") (PVar "acc")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EVar "acc") (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "owner")) (EListLit (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None")))) (EVar "acc"))))) (EVar "typed")) (EFieldAccess (EVar "state") "sessionMethods"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "owner") (PVar "members") (PVar "ds")) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EListLit (EVar "owner"))) (EVar "members"))) (EVar "noDeclLoc")) (EVar "ds")))) (EListLit)) (EVar "named"))) (DoLet false false (PVar "instances") (EApp (EApp (EMethodRef "map") (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EVar "UseName") (EListLit (EVar "owner")))) (EVar "noDeclLoc")))) (EFieldAccess (EVar "state") "sessionInstances"))) (DoLet false false (PVar "ownImports") (EApp (EApp (EMethodRef "filter") (EVar "libraryImport")) (EVar "local"))) (DoLet false false (PVar "ownMembers") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" PWild (PCon "UseGroup" PWild (PVar "members")) PWild) () (EApp (EApp (EMethodRef "map") (EVar "memberName")) (EVar "members"))) (arm PWild () (EListLit))))) (EVar "ownImports"))) (DoLet false false (PVar "opened") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "sameImport") (EVar "d"))) (EVar "ownImports"))))) (EFieldAccess (EVar "state") "importedModules"))) (DoLet false false (PVar "carried") (EApp (EApp (EApp (EVar "M.foldRightWithKey") (ELam ((PVar "name") (PTuple (PVar "path") (PVar "member")) (PVar "acc")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "t")) (EBinOp "==" (EApp (EVar "fst") (EVar "t")) (EVar "name")))) (EVar "ownTypes"))) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "ownMembers"))) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EVar "path")) (EListLit (EVar "member")))) (EVar "noDeclLoc")) (EVar "acc"))))) (EListLit)) (EFieldAccess (EVar "state") "importedNames"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "instances") (EVar "opened")) (EVar "carried")) (EVar "imported")) (EApp (EApp (EMethodRef "map") (EVar "exportValue")) (EVar "local"))))))
(DTypeSig false "exportValue" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "exportValue" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "True")) (EVar "name")) (EVar "ty")) (EVar "loc")))
(DFunDef false "exportValue" ((PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") (PVar "loc") (PVar "id"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "loc")) (EVar "id")))
(DFunDef false "exportValue" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "True")) (EVar "binds")))
(DFunDef false "exportValue" ((PCon "DAttrib" (PVar "attr") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attr")) (EApp (EVar "exportValue") (EVar "d"))))
(DFunDef false "exportValue" ((PAs "d" (PRec "DData" ((rf "dataName" PWild)) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataVis" (EVar "VisPublic")))))
(DFunDef false "exportValue" ((PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeParams" None) (rf "newtypeParamKinds" None) (rf "newtypeCtor" None) (rf "newtypeCtorBinders" None) (rf "newtypeFieldTy" None) (rf "newtypeDerives" None) (rf "newtypeOrigin" None) (rf "newtypeNameLoc" None)) true)) (ERecordCreate "DData" ((fa "dataVis" (EVar "VisPublic")) (fa "dataName" (EVar "newtypeName")) (fa "dataParams" (EVar "newtypeParams")) (fa "dataParamKinds" (EVar "newtypeParamKinds")) (fa "dataCtors" (EListLit (EApp (EApp (EVar "Variant") (EVar "newtypeCtor")) (EApp (EVar "ConPos") (EListLit (EVar "newtypeFieldTy")))))) (fa "dataCtorBinders" (EListLit (EVar "newtypeCtorBinders"))) (fa "dataDerives" (EVar "newtypeDerives")) (fa "dataOrigin" (EVar "newtypeOrigin")) (fa "dataExtern" (EVar "False")) (fa "dataNameLoc" (EVar "newtypeNameLoc")) (fa "dataCtorLocs" (EListLit (EVar "newtypeNameLoc"))))))
(DFunDef false "exportValue" ((PAs "d" (PRec "DTypeAlias" ((rf "tyAliasName" PWild)) false))) (EVariantUpdate "DTypeAlias" (EVar "d") ((fa "tyAliasPub" (EVar "True")))))
(DFunDef false "exportValue" ((PAs "d" (PRec "DInterface" ((rf "ifaceOrigin" PWild)) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "pub" (EVar "True")))))
(DFunDef false "exportValue" ((PAs "d" (PRec "DImpl" ((rf "implOrigin" PWild)) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "pub" (EVar "True")))))
(DFunDef false "exportValue" ((PCon "DEffect" PWild (PVar "name") (PVar "domain") (PVar "axes") (PVar "origin") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DEffect") (EVar "True")) (EVar "name")) (EVar "domain")) (EVar "axes")) (EVar "origin")) (EVar "loc")))
(DFunDef false "exportValue" ((PAs "d" (POr (PCon "DExtern" PWild) (PCon "DUse" PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild)))) (EVar "d"))
