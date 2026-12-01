# META
source_lines=333
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{
  Decl(..), Expr(..), Lit(..), Pat(..), Loc, UsePath(..), UseMember(..),
  noDeclLoc, noBinderId
}
import frontend.desugar.{desugarIn}
import frontend.resolve.{
  ResolveWalk, ResError, ResolvedModule, ResolvedProgram, assembleResolved,
  resolveModuleIn, resolvedModuleErrors, resolvedExports
}
import frontend.visibility.{ModuleExports}
import types.module_interface.{freshModuleSerial}
import frontend.name_scope.{declaredValueSets}
import backend.bc_object.{
  BytecodeObject, FunctionCode, Reference(..), encodeObject
}
import bytes as B
import array as A
import list.{indexed, reverse}
import ir.core_ir.{LinkedBinding(..), LinkedRows, linkedRowsOf}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omLookup}
import types.private_mangle.{mangledName}
import types.publish.{
  PubScheme, CheckedProgram, CompletedMains, emptyCompletedMains, saveMainType,
  liveCells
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

data History = History {
  walk : ResolveWalk,
  terminal : ResolvedModule,
  known : OrdMap ModuleExports,
  past : List ResolvedModule,
  codeUnits : List (String, List Decl),
  keys : List String,
}

export data ReplSession = ReplSession {
  machine : VmSession,
  symbols : OrdMap Binding,
  scope : OrdMap Binding,
  history : History,
  completed : CompletedMains,
  beforeResult : Option ReplSession,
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
      (History walk end omEmpty [] [] [])
      emptyCompletedMains
      None)

export data ReplInput = ReplInput {
  prior : ReplSession,
  owner : String,
  unit : ResolvedModule,
  codeDecls : List Decl,
  source : String,
  expressionOnly : Bool,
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
  let enter =
    DFunDef True "main" [] (EApp (EVar resultName) (ELit LUnit)) site noBinderId
  prepare True state source [compute, enter]

prepare : Bool ->
  ReplSession ->
  String ->
  List Decl ->
  Result (List ResError) ReplInput
prepare expressionOnly state source parsed =
  let h = state.history
  let owner = "@repl" ++ intToString (freshModuleSerial ())
  let own = desugarIn owner parsed
  let local = inputDecls state own
  let m = resolveModuleIn h.walk None h.known owner local
  match resolvedModuleErrors m
    [] =>
      let surface =
        if all definesOnlyValues own then map exportValue own else local
      Ok (ReplInput state owner m surface source expressionOnly)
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

appendInput : ReplInput -> History -> History
appendInput input h =
  let known = match resolvedExports input.unit
    Some exports => omInsert input.owner exports h.known
    None => h.known
  { h |
    known = known,
    past = input.unit :: h.past,
    codeUnits = (input.owner, input.codeDecls) :: h.codeUnits,
    keys = input.source :: h.keys,
  }

export
inputOwner : ReplInput -> String
inputOwner input = input.owner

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
      (b => LinkedBinding (b : Binding).symbol b.owner 0 0)
      (M.values state.symbols))
    []
    []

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
  let functions = arrayFromList object.functions
  let index acc (i, ref) = match ref
    GlobalDefinition name => omInsert name i acc
    BytecodeFunction target => match A.get target functions
      Some f if (f : FunctionCode).argumentCount > 0 && f.captureCount == 0 =>
        omInsert f.name i acc
      _ => acc
    _ => acc
  let refs = fold index omEmpty (indexed object.references)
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
  program <- loadInput state object
  let read (name, symbol, scheme, i) = do
    value <- vmReadBinding program i
    Ok (name, Binding owner symbol name scheme value)
  saved <- traverse read exports
  Ok
    (fold
      install
      { state | history = appendInput input state.history, beforeResult = None }
      saved)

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
  entry <- match (filter
    ((_, f) =>
      (f : FunctionCode).name == "main"
        && f.argumentCount == 0
        && f.captureCount == 0)
    (indexed object.functions))
    [(i, _)] => Ok i
    _ => Err "missing unique nullary expression entry"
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

install : ReplSession -> (String, Binding) -> ReplSession
install current (name, b) = { current |
  symbols = omInsert b.symbol b current.symbols,
  scope = omInsert name b current.scope,
}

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
    M.foldrWithKey (name b acc => add acc name b) omEmpty state.scope
  let imported =
    M.foldrWithKey
      (owner members ds =>
        DUse False (UseGroup [owner] members) noDeclLoc :: ds)
      []
      grouped
  imported ++ map exportValue local

exportValue : Decl -> Decl
exportValue (DTypeSig _ name ty loc) = DTypeSig True name ty loc
exportValue (DFunDef _ name pats body loc id) =
  DFunDef True name pats body loc id
exportValue (DLetGroup _ binds) = DLetGroup True binds
exportValue (DAttrib attr d) = DAttrib attr (exportValue d)
exportValue (d@(DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DProp _ _ _ _ | DTest _ _ _ | DInterface {} | DImpl {} | DTypeAlias {} | DNewtype {})) =
  d
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "Pat" true) (mem "Loc" false) (mem "UsePath" true) (mem "UseMember" true) (mem "noDeclLoc" false) (mem "noBinderId" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" false) (mem "ResError" false) (mem "ResolvedModule" false) (mem "ResolvedProgram" false) (mem "assembleResolved" false) (mem "resolveModuleIn" false) (mem "resolvedModuleErrors" false) (mem "resolvedExports" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "freshModuleSerial" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredValueSets" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "encodeObject" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedBinding" true) (mem "LinkedRows" false) (mem "linkedRowsOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangledName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "CheckedProgram" false) (mem "CompletedMains" false) (mem "emptyCompletedMains" false) (mem "saveMainType" false) (mem "liveCells" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "StepKeys" true))))
(DUse false (UseAlias ("map") "M"))
(DData Private "Binding" () ((variant "Binding" (ConNamed (field "owner" (TyCon "String")) (field "symbol" (TyCon "String")) (field "declaredAs" (TyCon "String")) (field "scheme" (TyCon "PubScheme")) (field "savedValue" (TyCon "VmValue"))))) ())
(DData Private "History" () ((variant "History" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "terminal" (TyCon "ResolvedModule")) (field "known" (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))) (field "past" (TyApp (TyCon "List") (TyCon "ResolvedModule"))) (field "codeUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "keys" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Abstract "ReplSession" () ((variant "ReplSession" (ConNamed (field "machine" (TyCon "VmSession")) (field "symbols" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "scope" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "history" (TyCon "History")) (field "completed" (TyCon "CompletedMains")) (field "beforeResult" (TyApp (TyCon "Option") (TyCon "ReplSession")))))) ())
(DTypeSig true "openSession" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession"))))))
(DFunDef false "openSession" ((PVar "walk") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmOpenSession") (EVar "args"))) (ELam ((PVar "machine")) (ELet false (PVar "end") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "walk")) (EVar "None")) (EVar "omEmpty")) (ELit (LString "@repl-check"))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplSession") (EVar "machine")) (EVar "omEmpty")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "History") (EVar "walk")) (EVar "end")) (EVar "omEmpty")) (EListLit)) (EListLit)) (EListLit))) (EVar "emptyCompletedMains")) (EVar "None")))))))
(DData Abstract "ReplInput" () ((variant "ReplInput" (ConNamed (field "prior" (TyCon "ReplSession")) (field "owner" (TyCon "String")) (field "unit" (TyCon "ResolvedModule")) (field "codeDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "source" (TyCon "String")) (field "expressionOnly" (TyCon "Bool"))))) ())
(DTypeSig true "prepareInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput"))))))
(DFunDef false "prepareInput" ((PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PTuple (PVar "values") PWild) (EApp (EVar "declaredValueSets") (EVar "parsed"))) (DoLet false false (PVar "decls") (EIf (EApp (EApp (EVar "omHasKey") (ELit (LString "main"))) (EVar "values")) (EVar "parsed") (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "noDeclLoc")) (EVar "noBinderId")) (EVar "parsed")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "False")) (EVar "state")) (EVar "source")) (EVar "decls")))))
(DTypeSig false "resultName" (TyCon "String"))
(DFunDef false "resultName" () (ELit (LString "$replValue")))
(DTypeSig true "prepareExpression" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepareExpression" ((PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EBlock (DoLet false false (PVar "compute") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "resultName")) (EListLit (EApp (EVar "PLit") (EVar "LUnit")))) (EVar "body")) (EVar "site")) (EVar "noBinderId"))) (DoLet false false (PVar "enter") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (ELit (LString "main"))) (EListLit)) (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "resultName"))) (EApp (EVar "ELit") (EVar "LUnit")))) (EVar "site")) (EVar "noBinderId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "True")) (EVar "state")) (EVar "source")) (EListLit (EVar "compute") (EVar "enter"))))))
(DTypeSig false "prepare" (TyFun (TyCon "Bool") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepare" ((PVar "expressionOnly") (PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoLet false false (PVar "owner") (EBinOp "++" (ELit (LString "@repl")) (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit))))) (DoLet false false (PVar "own") (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EVar "parsed"))) (DoLet false false (PVar "local") (EApp (EApp (EVar "inputDecls") (EVar "state")) (EVar "own"))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EFieldAccess (EVar "h") "walk")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EVar "owner")) (EVar "local"))) (DoExpr (EMatch (EApp (EVar "resolvedModuleErrors") (EVar "m")) (arm (PList) () (EBlock (DoLet false false (PVar "surface") (EIf (EApp (EApp (EVar "all") (EVar "definesOnlyValues")) (EVar "own")) (EApp (EApp (EVar "map") (EVar "exportValue")) (EVar "own")) (EVar "local"))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplInput") (EVar "state")) (EVar "owner")) (EVar "m")) (EVar "surface")) (EVar "source")) (EVar "expressionOnly")))))) (arm (PVar "errors") () (EApp (EVar "Err") (EVar "errors")))))))
(DTypeSig false "definesOnlyValues" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "definesOnlyValues" ((POr (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DLetGroup" PWild PWild))) (EVar "True"))
(DFunDef false "definesOnlyValues" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definesOnlyValues") (EVar "d")))
(DFunDef false "definesOnlyValues" (PWild) (EVar "False"))
(DTypeSig true "inputCodeUnits" (TyFun (TyCon "ReplInput") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "inputCodeUnits" ((PVar "input") (PVar "current")) (EApp (EVar "reverse") (EBinOp "::" (ETuple (EFieldAccess (EVar "input") "owner") (EVar "current")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "codeUnits"))))
(DTypeSig false "appendInput" (TyFun (TyCon "ReplInput") (TyFun (TyCon "History") (TyCon "History"))))
(DFunDef false "appendInput" ((PVar "input") (PVar "h")) (EBlock (DoLet false false (PVar "known") (EMatch (EApp (EVar "resolvedExports") (EFieldAccess (EVar "input") "unit")) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "input") "owner")) (EVar "exports")) (EFieldAccess (EVar "h") "known"))) (arm (PCon "None") () (EFieldAccess (EVar "h") "known")))) (DoExpr (ERecordUpdate (EVar "h") ((fa "known" (EVar "known")) (fa "past" (EBinOp "::" (EFieldAccess (EVar "input") "unit") (EFieldAccess (EVar "h") "past"))) (fa "codeUnits" (EBinOp "::" (ETuple (EFieldAccess (EVar "input") "owner") (EFieldAccess (EVar "input") "codeDecls")) (EFieldAccess (EVar "h") "codeUnits"))) (fa "keys" (EBinOp "::" (EFieldAccess (EVar "input") "source") (EFieldAccess (EVar "h") "keys"))))))))
(DTypeSig true "inputOwner" (TyFun (TyCon "ReplInput") (TyCon "String")))
(DFunDef false "inputOwner" ((PVar "input")) (EFieldAccess (EVar "input") "owner"))
(DTypeSig true "inputProgram" (TyFun (TyCon "ReplInput") (TyCon "ResolvedProgram")))
(DFunDef false "inputProgram" ((PVar "input")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EFieldAccess (EVar "input") "prior") "history")) (DoExpr (EApp (EApp (EVar "assembleResolved") (EFieldAccess (EVar "h") "walk")) (EApp (EVar "reverse") (EBinOp "::" (EFieldAccess (EVar "h") "terminal") (EBinOp "::" (EFieldAccess (EVar "input") "unit") (EFieldAccess (EVar "h") "past"))))))))
(DTypeSig true "inputSteps" (TyFun (TyCon "ReplInput") (TyCon "StepKeys")))
(DFunDef false "inputSteps" ((PVar "input")) (EBlock (DoLet false false (PVar "current") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "input") "source")))) (DoExpr (EApp (EApp (EVar "RecordingWithValues") (EApp (EVar "reverse") (EBinOp "::" (EVar "None") (EBinOp "::" (EVar "current") (EApp (EApp (EVar "map") (EVar "Some")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "keys")))))) (EFieldAccess (EFieldAccess (EVar "input") "prior") "completed")))))
(DTypeSig true "bindingScheme" (TyFun (TyCon "String") (TyFun (TyCon "ReplSession") (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "bindingScheme" ((PVar "name") (PVar "state")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "scheme"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "scope"))))
(DTypeSig true "sessionRows" (TyFun (TyCon "ReplSession") (TyCon "LinkedRows")))
(DFunDef false "sessionRows" ((PVar "state")) (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EVar "LinkedBinding") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "symbol")) (EFieldAccess (EVar "b") "owner")) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "M.values") (EFieldAccess (EVar "state") "symbols")))) (EListLit)) (EListLit)))
(DTypeSig true "loadInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "BytecodeObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram"))))))
(DFunDef false "loadInput" ((PVar "state") (PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EApp (EVar "vmLoadInput") (EFieldAccess (EVar "state") "machine")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "filterMap") (EApp (EVar "inputBinding") (EVar "state"))) (EFieldAccess (EVar "object") "references")))))))
(DTypeSig false "inputBinding" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Reference") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "VmValue"))))))
(DFunDef false "inputBinding" ((PVar "state") (PCon "GlobalImport" (PVar "owner") (PVar "name"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "symbols")) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "owner") (EVar "owner")))) (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name") (EFieldAccess (EVar "b") "savedValue")))) (arm PWild () (EVar "None"))))
(DFunDef false "inputBinding" (PWild PWild) (EVar "None"))
(DTypeSig false "checkInputOwner" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkInputOwner" ((PVar "input") (PVar "object")) (EIf (EBinOp "==" (EFieldAccess (EVar "object") "moduleName") (EFieldAccess (EVar "input") "owner")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "compiled object belongs to a different REPL input")))))
(DTypeSig true "acceptDeclarations" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))))
(DFunDef false "acceptDeclarations" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EApp (EVar "Err") (ELit (LString "expected REPL declarations"))) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (ELet false (PVar "functions") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "object") "functions")) (ELet false (PVar "index") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "i") (PVar "ref"))) (EMatch (EVar "ref") (arm (PCon "GlobalDefinition" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "i")) (EVar "acc"))) (arm (PCon "BytecodeFunction" (PVar "target")) () (EMatch (EApp (EApp (EVar "A.get") (EVar "target")) (EVar "functions")) (arm (PCon "Some" (PVar "f")) ((GBool (EBinOp "&&" (EBinOp ">" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "argumentCount") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "f") "name")) (EVar "i")) (EVar "acc"))) (arm PWild () (EVar "acc")))) (arm PWild () (EVar "acc"))))) (ELet false (PVar "refs") (EApp (EApp (EApp (EVar "fold") (EVar "index")) (EVar "omEmpty")) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "references"))) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EVar "refs")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "no VM binding for ")) (EVar "name")))) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "liveCells") (EVar "name")) (EVar "scheme")))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "add a type annotation for '")) (EVar "name")) (ELit (LString "' before saving it"))))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Ok") (ETuple (EVar "name") (EVar "symbol") (EVar "scheme") (EVar "i"))))))))) (EVar "names"))) (ELam ((PVar "exports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EVar "state")) (EVar "object"))) (ELam ((PVar "program")) (ELet false (PVar "read") (ELam ((PTuple (PVar "name") (PVar "symbol") (PVar "scheme") (PVar "i"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmReadBinding") (EVar "program")) (EVar "i"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EVar "symbol")) (EVar "name")) (EVar "scheme")) (EVar "value"))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "read")) (EVar "exports"))) (ELam ((PVar "saved")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "fold") (EVar "install")) (ERecordUpdate (EVar "state") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "state") "history"))) (fa "beforeResult" (EVar "None"))))) (EVar "saved"))))))))))))))))))))
(DTypeSig true "acceptExpression" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyCon "CheckedProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "ReplSession") (TyCon "VmValue"))))))))
(DFunDef false "acceptExpression" ((PVar "input") (PVar "object") (PVar "checked")) (ELet false (PVar "owner") (EFieldAccess (EVar "input") "owner") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "expected a single REPL expression"))))) (ELam (PWild) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (ELet false (PVar "base") (EApp (EApp (EVar "optionOr") (EVar "state")) (EFieldAccess (EVar "state") "beforeResult")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "saveMainType") (EVar "owner")) (EVar "resultName")) (EVar "checked")) (EFieldAccess (EVar "base") "completed"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "stored") (PVar "completed")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "f"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "name") (ELit (LString "main"))) (EBinOp "==" (EFieldAccess (EVar "f") "argumentCount") (ELit (LInt 0)))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "functions"))) (arm (PList (PTuple (PVar "i") PWild)) () (EApp (EVar "Ok") (EVar "i"))) (arm PWild () (EApp (EVar "Err") (ELit (LString "missing unique nullary expression entry")))))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EVar "state")) (EVar "object"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmRunValue") (EVar "program")) (EVar "entry"))) (ELam ((PVar "value")) (ELet false (PVar "binding") (EApp (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "resultName"))) (EVar "resultName")) (EVar "stored")) (EVar "value")) (ELet false (PVar "next") (ERecordUpdate (EVar "base") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "base") "history"))) (fa "beforeResult" (EApp (EVar "Some") (EVar "base"))) (fa "completed" (EVar "completed")))) (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "install") (EVar "next")) (ETuple (ELit (LString "it")) (EVar "binding"))) (EVar "value")))))))))))))))))))))))
(DTypeSig false "install" (TyFun (TyCon "ReplSession") (TyFun (TyTuple (TyCon "String") (TyCon "Binding")) (TyCon "ReplSession"))))
(DFunDef false "install" ((PVar "current") (PTuple (PVar "name") (PVar "b"))) (ERecordUpdate (EVar "current") ((fa "symbols" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "symbol")) (EVar "b")) (EFieldAccess (EVar "current") "symbols"))) (fa "scope" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "b")) (EFieldAccess (EVar "current") "scope"))))))
(DTypeSig true "inputDecls" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "inputDecls" ((PVar "state") (PVar "local")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "methods")) (EApp (EVar "declaredValueSets") (EVar "local"))) (DoLet false true (PVar "add") (ELam ((PVar "grouped")) (ELam ((PVar "name")) (ELam ((PVar "binding")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EVar "grouped") (EBlock (DoLet false false (PVar "origin") (EFieldAccess (EAnnot (EVar "binding") (TyCon "Binding")) "declaredAs")) (DoLet false false (PVar "alias") (EIf (EBinOp "==" (EVar "name") (EVar "origin")) (EVar "None") (EApp (EVar "Some") (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "binding") "owner")) (EListLit (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "origin")) (EVar "False")) (EVar "noDeclLoc")) (EVar "alias")))) (EVar "grouped"))))))))) (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "name") (PVar "b") (PVar "acc")) (EApp (EApp (EApp (EVar "add") (EVar "acc")) (EVar "name")) (EVar "b")))) (EVar "omEmpty")) (EFieldAccess (EVar "state") "scope"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "owner") (PVar "members") (PVar "ds")) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EListLit (EVar "owner"))) (EVar "members"))) (EVar "noDeclLoc")) (EVar "ds")))) (EListLit)) (EVar "grouped"))) (DoExpr (EBinOp "++" (EVar "imported") (EApp (EApp (EVar "map") (EVar "exportValue")) (EVar "local"))))))
(DTypeSig false "exportValue" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "exportValue" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "True")) (EVar "name")) (EVar "ty")) (EVar "loc")))
(DFunDef false "exportValue" ((PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") (PVar "loc") (PVar "id"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "loc")) (EVar "id")))
(DFunDef false "exportValue" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "True")) (EVar "binds")))
(DFunDef false "exportValue" ((PCon "DAttrib" (PVar "attr") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attr")) (EApp (EVar "exportValue") (EVar "d"))))
(DFunDef false "exportValue" ((PAs "d" (POr (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild) (PRec "DInterface" () false) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "Pat" true) (mem "Loc" false) (mem "UsePath" true) (mem "UseMember" true) (mem "noDeclLoc" false) (mem "noBinderId" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarIn" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" false) (mem "ResError" false) (mem "ResolvedModule" false) (mem "ResolvedProgram" false) (mem "assembleResolved" false) (mem "resolveModuleIn" false) (mem "resolvedModuleErrors" false) (mem "resolvedExports" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "freshModuleSerial" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "declaredValueSets" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "encodeObject" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "reverse" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "LinkedBinding" true) (mem "LinkedRows" false) (mem "linkedRowsOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangledName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "CheckedProgram" false) (mem "CompletedMains" false) (mem "emptyCompletedMains" false) (mem "saveMainType" false) (mem "liveCells" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "StepKeys" true))))
(DUse false (UseAlias ("map") "M"))
(DData Private "Binding" () ((variant "Binding" (ConNamed (field "owner" (TyCon "String")) (field "symbol" (TyCon "String")) (field "declaredAs" (TyCon "String")) (field "scheme" (TyCon "PubScheme")) (field "savedValue" (TyCon "VmValue"))))) ())
(DData Private "History" () ((variant "History" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "terminal" (TyCon "ResolvedModule")) (field "known" (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))) (field "past" (TyApp (TyCon "List") (TyCon "ResolvedModule"))) (field "codeUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "keys" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Abstract "ReplSession" () ((variant "ReplSession" (ConNamed (field "machine" (TyCon "VmSession")) (field "symbols" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "scope" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "history" (TyCon "History")) (field "completed" (TyCon "CompletedMains")) (field "beforeResult" (TyApp (TyCon "Option") (TyCon "ReplSession")))))) ())
(DTypeSig true "openSession" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession"))))))
(DFunDef false "openSession" ((PVar "walk") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmOpenSession") (EVar "args"))) (ELam ((PVar "machine")) (ELet false (PVar "end") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "walk")) (EVar "None")) (EVar "omEmpty")) (ELit (LString "@repl-check"))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplSession") (EVar "machine")) (EVar "omEmpty")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "History") (EVar "walk")) (EVar "end")) (EVar "omEmpty")) (EListLit)) (EListLit)) (EListLit))) (EVar "emptyCompletedMains")) (EVar "None")))))))
(DData Abstract "ReplInput" () ((variant "ReplInput" (ConNamed (field "prior" (TyCon "ReplSession")) (field "owner" (TyCon "String")) (field "unit" (TyCon "ResolvedModule")) (field "codeDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "source" (TyCon "String")) (field "expressionOnly" (TyCon "Bool"))))) ())
(DTypeSig true "prepareInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput"))))))
(DFunDef false "prepareInput" ((PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PTuple (PVar "values") PWild) (EApp (EVar "declaredValueSets") (EVar "parsed"))) (DoLet false false (PVar "decls") (EIf (EApp (EApp (EVar "omHasKey") (ELit (LString "main"))) (EVar "values")) (EVar "parsed") (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (ELit (LString "main"))) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit"))) (EVar "noDeclLoc")) (EVar "noBinderId")) (EVar "parsed")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "False")) (EVar "state")) (EVar "source")) (EVar "decls")))))
(DTypeSig false "resultName" (TyCon "String"))
(DFunDef false "resultName" () (ELit (LString "$replValue")))
(DTypeSig true "prepareExpression" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepareExpression" ((PVar "state") (PVar "source") (PVar "site") (PVar "body")) (EBlock (DoLet false false (PVar "compute") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "resultName")) (EListLit (EApp (EVar "PLit") (EVar "LUnit")))) (EVar "body")) (EVar "site")) (EVar "noBinderId"))) (DoLet false false (PVar "enter") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (ELit (LString "main"))) (EListLit)) (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (EVar "resultName"))) (EApp (EVar "ELit") (EVar "LUnit")))) (EVar "site")) (EVar "noBinderId"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "True")) (EVar "state")) (EVar "source")) (EListLit (EVar "compute") (EVar "enter"))))))
(DTypeSig false "prepare" (TyFun (TyCon "Bool") (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput")))))))
(DFunDef false "prepare" ((PVar "expressionOnly") (PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoLet false false (PVar "owner") (EBinOp "++" (ELit (LString "@repl")) (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit))))) (DoLet false false (PVar "own") (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EVar "parsed"))) (DoLet false false (PVar "local") (EApp (EApp (EVar "inputDecls") (EVar "state")) (EVar "own"))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EFieldAccess (EVar "h") "walk")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EVar "owner")) (EVar "local"))) (DoExpr (EMatch (EApp (EVar "resolvedModuleErrors") (EVar "m")) (arm (PList) () (EBlock (DoLet false false (PVar "surface") (EIf (EApp (EApp (EDictApp "all") (EVar "definesOnlyValues")) (EVar "own")) (EApp (EApp (EMethodRef "map") (EVar "exportValue")) (EVar "own")) (EVar "local"))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ReplInput") (EVar "state")) (EVar "owner")) (EVar "m")) (EVar "surface")) (EVar "source")) (EVar "expressionOnly")))))) (arm (PVar "errors") () (EApp (EVar "Err") (EVar "errors")))))))
(DTypeSig false "definesOnlyValues" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "definesOnlyValues" ((POr (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DLetGroup" PWild PWild))) (EVar "True"))
(DFunDef false "definesOnlyValues" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "definesOnlyValues") (EVar "d")))
(DFunDef false "definesOnlyValues" (PWild) (EVar "False"))
(DTypeSig true "inputCodeUnits" (TyFun (TyCon "ReplInput") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "inputCodeUnits" ((PVar "input") (PVar "current")) (EApp (EVar "reverse") (EBinOp "::" (ETuple (EFieldAccess (EVar "input") "owner") (EVar "current")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "codeUnits"))))
(DTypeSig false "appendInput" (TyFun (TyCon "ReplInput") (TyFun (TyCon "History") (TyCon "History"))))
(DFunDef false "appendInput" ((PVar "input") (PVar "h")) (EBlock (DoLet false false (PVar "known") (EMatch (EApp (EVar "resolvedExports") (EFieldAccess (EVar "input") "unit")) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "input") "owner")) (EVar "exports")) (EFieldAccess (EVar "h") "known"))) (arm (PCon "None") () (EFieldAccess (EVar "h") "known")))) (DoExpr (ERecordUpdate (EVar "h") ((fa "known" (EVar "known")) (fa "past" (EBinOp "::" (EFieldAccess (EVar "input") "unit") (EFieldAccess (EVar "h") "past"))) (fa "codeUnits" (EBinOp "::" (ETuple (EFieldAccess (EVar "input") "owner") (EFieldAccess (EVar "input") "codeDecls")) (EFieldAccess (EVar "h") "codeUnits"))) (fa "keys" (EBinOp "::" (EFieldAccess (EVar "input") "source") (EFieldAccess (EVar "h") "keys"))))))))
(DTypeSig true "inputOwner" (TyFun (TyCon "ReplInput") (TyCon "String")))
(DFunDef false "inputOwner" ((PVar "input")) (EFieldAccess (EVar "input") "owner"))
(DTypeSig true "inputProgram" (TyFun (TyCon "ReplInput") (TyCon "ResolvedProgram")))
(DFunDef false "inputProgram" ((PVar "input")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EFieldAccess (EVar "input") "prior") "history")) (DoExpr (EApp (EApp (EVar "assembleResolved") (EFieldAccess (EVar "h") "walk")) (EApp (EVar "reverse") (EBinOp "::" (EFieldAccess (EVar "h") "terminal") (EBinOp "::" (EFieldAccess (EVar "input") "unit") (EFieldAccess (EVar "h") "past"))))))))
(DTypeSig true "inputSteps" (TyFun (TyCon "ReplInput") (TyCon "StepKeys")))
(DFunDef false "inputSteps" ((PVar "input")) (EBlock (DoLet false false (PVar "current") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "input") "source")))) (DoExpr (EApp (EApp (EVar "RecordingWithValues") (EApp (EVar "reverse") (EBinOp "::" (EVar "None") (EBinOp "::" (EVar "current") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "input") "prior") "history") "keys")))))) (EFieldAccess (EFieldAccess (EVar "input") "prior") "completed")))))
(DTypeSig true "bindingScheme" (TyFun (TyCon "String") (TyFun (TyCon "ReplSession") (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "bindingScheme" ((PVar "name") (PVar "state")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "scheme"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "scope"))))
(DTypeSig true "sessionRows" (TyFun (TyCon "ReplSession") (TyCon "LinkedRows")))
(DFunDef false "sessionRows" ((PVar "state")) (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EVar "LinkedBinding") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "symbol")) (EFieldAccess (EVar "b") "owner")) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "M.values") (EFieldAccess (EVar "state") "symbols")))) (EListLit)) (EListLit)))
(DTypeSig true "loadInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "BytecodeObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram"))))))
(DFunDef false "loadInput" ((PVar "state") (PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EApp (EVar "vmLoadInput") (EFieldAccess (EVar "state") "machine")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "inputBinding") (EVar "state"))) (EFieldAccess (EVar "object") "references")))))))
(DTypeSig false "inputBinding" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Reference") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "VmValue"))))))
(DFunDef false "inputBinding" ((PVar "state") (PCon "GlobalImport" (PVar "owner") (PVar "name"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "symbols")) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "owner") (EVar "owner")))) (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name") (EFieldAccess (EVar "b") "savedValue")))) (arm PWild () (EVar "None"))))
(DFunDef false "inputBinding" (PWild PWild) (EVar "None"))
(DTypeSig false "checkInputOwner" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkInputOwner" ((PVar "input") (PVar "object")) (EIf (EBinOp "==" (EFieldAccess (EVar "object") "moduleName") (EFieldAccess (EVar "input") "owner")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "compiled object belongs to a different REPL input")))))
(DTypeSig true "acceptDeclarations" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))))
(DFunDef false "acceptDeclarations" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EApp (EVar "Err") (ELit (LString "expected REPL declarations"))) (EApp (EVar "Ok") (ELit LUnit)))) (ELam (PWild) (ELet false (PVar "functions") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "object") "functions")) (ELet false (PVar "index") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "i") (PVar "ref"))) (EMatch (EVar "ref") (arm (PCon "GlobalDefinition" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "i")) (EVar "acc"))) (arm (PCon "BytecodeFunction" (PVar "target")) () (EMatch (EApp (EApp (EVar "A.get") (EVar "target")) (EVar "functions")) (arm (PCon "Some" (PVar "f")) ((GBool (EBinOp "&&" (EBinOp ">" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "argumentCount") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "f") "name")) (EVar "i")) (EVar "acc"))) (arm PWild () (EVar "acc")))) (arm PWild () (EVar "acc"))))) (ELet false (PVar "refs") (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "index")) (EVar "omEmpty")) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "references"))) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EVar "refs")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "no VM binding for ")) (EVar "name")))) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "liveCells") (EVar "name")) (EVar "scheme")))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "add a type annotation for '")) (EVar "name")) (ELit (LString "' before saving it"))))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Ok") (ETuple (EVar "name") (EVar "symbol") (EVar "scheme") (EVar "i"))))))))) (EVar "names"))) (ELam ((PVar "exports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EVar "state")) (EVar "object"))) (ELam ((PVar "program")) (ELet false (PVar "read") (ELam ((PTuple (PVar "name") (PVar "symbol") (PVar "scheme") (PVar "i"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmReadBinding") (EVar "program")) (EVar "i"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EVar "symbol")) (EVar "name")) (EVar "scheme")) (EVar "value"))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "read")) (EVar "exports"))) (ELam ((PVar "saved")) (EApp (EVar "Ok") (EApp (EApp (EApp (EMethodRef "fold") (EVar "install")) (ERecordUpdate (EVar "state") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "state") "history"))) (fa "beforeResult" (EVar "None"))))) (EVar "saved"))))))))))))))))))))
(DTypeSig true "acceptExpression" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyCon "CheckedProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "ReplSession") (TyCon "VmValue"))))))))
(DFunDef false "acceptExpression" ((PVar "input") (PVar "object") (PVar "checked")) (ELet false (PVar "owner") (EFieldAccess (EVar "input") "owner") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInputOwner") (EVar "input")) (EVar "object"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "input") "expressionOnly") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "expected a single REPL expression"))))) (ELam (PWild) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (ELet false (PVar "base") (EApp (EApp (EVar "optionOr") (EVar "state")) (EFieldAccess (EVar "state") "beforeResult")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "saveMainType") (EVar "owner")) (EVar "resultName")) (EVar "checked")) (EFieldAccess (EVar "base") "completed"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "stored") (PVar "completed")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "f"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "name") (ELit (LString "main"))) (EBinOp "==" (EFieldAccess (EVar "f") "argumentCount") (ELit (LInt 0)))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "functions"))) (arm (PList (PTuple (PVar "i") PWild)) () (EApp (EVar "Ok") (EVar "i"))) (arm PWild () (EApp (EVar "Err") (ELit (LString "missing unique nullary expression entry")))))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EVar "state")) (EVar "object"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmRunValue") (EVar "program")) (EVar "entry"))) (ELam ((PVar "value")) (ELet false (PVar "binding") (EApp (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "resultName"))) (EVar "resultName")) (EVar "stored")) (EVar "value")) (ELet false (PVar "next") (ERecordUpdate (EVar "base") ((fa "history" (EApp (EApp (EVar "appendInput") (EVar "input")) (EFieldAccess (EVar "base") "history"))) (fa "beforeResult" (EApp (EVar "Some") (EVar "base"))) (fa "completed" (EVar "completed")))) (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "install") (EVar "next")) (ETuple (ELit (LString "it")) (EVar "binding"))) (EVar "value")))))))))))))))))))))))
(DTypeSig false "install" (TyFun (TyCon "ReplSession") (TyFun (TyTuple (TyCon "String") (TyCon "Binding")) (TyCon "ReplSession"))))
(DFunDef false "install" ((PVar "current") (PTuple (PVar "name") (PVar "b"))) (ERecordUpdate (EVar "current") ((fa "symbols" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "symbol")) (EVar "b")) (EFieldAccess (EVar "current") "symbols"))) (fa "scope" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "b")) (EFieldAccess (EVar "current") "scope"))))))
(DTypeSig true "inputDecls" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "inputDecls" ((PVar "state") (PVar "local")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "methods")) (EApp (EVar "declaredValueSets") (EVar "local"))) (DoLet false true (PVar "add") (ELam ((PVar "grouped")) (ELam ((PVar "name")) (ELam ((PVar "binding")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EVar "grouped") (EBlock (DoLet false false (PVar "origin") (EFieldAccess (EAnnot (EVar "binding") (TyCon "Binding")) "declaredAs")) (DoLet false false (PVar "alias") (EIf (EBinOp "==" (EVar "name") (EVar "origin")) (EVar "None") (EApp (EVar "Some") (EVar "name")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EVar "binding") "owner")) (EListLit (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "origin")) (EVar "False")) (EVar "noDeclLoc")) (EVar "alias")))) (EVar "grouped"))))))))) (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "name") (PVar "b") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "add") (EVar "acc")) (EVar "name")) (EVar "b")))) (EVar "omEmpty")) (EFieldAccess (EVar "state") "scope"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "owner") (PVar "members") (PVar "ds")) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EListLit (EVar "owner"))) (EVar "members"))) (EVar "noDeclLoc")) (EVar "ds")))) (EListLit)) (EVar "grouped"))) (DoExpr (EBinOp "++" (EVar "imported") (EApp (EApp (EMethodRef "map") (EVar "exportValue")) (EVar "local"))))))
(DTypeSig false "exportValue" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "exportValue" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "True")) (EVar "name")) (EVar "ty")) (EVar "loc")))
(DFunDef false "exportValue" ((PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") (PVar "loc") (PVar "id"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "loc")) (EVar "id")))
(DFunDef false "exportValue" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "True")) (EVar "binds")))
(DFunDef false "exportValue" ((PCon "DAttrib" (PVar "attr") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attr")) (EApp (EVar "exportValue") (EVar "d"))))
(DFunDef false "exportValue" ((PAs "d" (POr (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild) (PRec "DInterface" () false) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
