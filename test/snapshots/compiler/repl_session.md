# META
source_lines=200
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Decl(..), UsePath(..), UseMember(..), noDeclLoc}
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
import types.publish.{PubScheme, liveCells}
import map as M

data Binding = Binding {
  owner : String,
  name : String,
  scheme : PubScheme,
  savedValue : VmValue,
}

data History = History {
  walk : ResolveWalk,
  terminal : ResolvedModule,
  known : OrdMap ModuleExports,
  past : List ResolvedModule,
  keys : List String,
}

export data ReplSession = ReplSession {
  machine : VmSession,
  symbols : OrdMap Binding,
  scope : OrdMap Binding,
  history : History,
}

export
openSession : ResolveWalk -> List String -> <IO> Result String ReplSession
openSession walk args = do
  machine <- vmOpenSession args
  let end = resolveModuleIn walk None omEmpty "@repl-check" []
  Ok (ReplSession machine omEmpty omEmpty (History walk end omEmpty [] []))

export data ReplInput = ReplInput {
  prior : ReplSession,
  owner : String,
  resolved : History,
}

export
prepareInput : ReplSession ->
  String ->
  List Decl ->
  Result (List ResError) ReplInput
prepareInput state source parsed =
  let h = state.history
  let owner = "@repl" ++ intToString (freshModuleSerial ())
  let local = inputDecls state (desugarIn owner parsed)
  let m = resolveModuleIn h.walk None h.known owner local
  match resolvedModuleErrors m
    [] =>
      let known = match resolvedExports m
        Some exports => omInsert owner exports h.known
        None => h.known
      let next =
        { h | known = known, past = m :: h.past, keys = source :: h.keys }
      Ok (ReplInput state owner next)
    errors => Err errors

export
inputOwner : ReplInput -> String
inputOwner input = input.owner

-- The empty terminal puts this input through the ordinary dependency recording
-- step. A later input can then use its published types.
export
inputProgram : ReplInput -> ResolvedProgram
inputProgram input =
  let h = input.resolved
  assembleResolved h.walk (reverse (h.terminal :: h.past))

export
inputKeys : ReplInput -> List (Option String)
inputKeys input = reverse (None :: map Some input.resolved.keys)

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
      (b => LinkedBinding (b : Binding).name b.owner 0 0)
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

-- The two tables change together only after every requested value is available.
export
acceptDeclarations : ReplInput ->
  BytecodeObject ->
  List (String, PubScheme) ->
  <IO> Result String ReplSession
acceptDeclarations input object names = do
  let state = input.prior
  _ <- if object.moduleName == input.owner then
    Ok ()
  else
    Err "compiled object belongs to a different REPL input"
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
    Ok (name, Binding owner symbol scheme value)
  saved <- traverse read exports
  Ok (fold install { state | history = input.resolved } saved)

install : ReplSession -> (String, Binding) -> ReplSession
install current (name, b) = { current |
  symbols = omInsert b.name b current.symbols,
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
      M.insertWith
        (++)
        (binding : Binding).owner
        [UseMember name False noDeclLoc None]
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
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UsePath" true) (mem "UseMember" true) (mem "noDeclLoc" false))))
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
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "liveCells" false))))
(DUse false (UseAlias ("map") "M"))
(DData Private "Binding" () ((variant "Binding" (ConNamed (field "owner" (TyCon "String")) (field "name" (TyCon "String")) (field "scheme" (TyCon "PubScheme")) (field "savedValue" (TyCon "VmValue"))))) ())
(DData Private "History" () ((variant "History" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "terminal" (TyCon "ResolvedModule")) (field "known" (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))) (field "past" (TyApp (TyCon "List") (TyCon "ResolvedModule"))) (field "keys" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Abstract "ReplSession" () ((variant "ReplSession" (ConNamed (field "machine" (TyCon "VmSession")) (field "symbols" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "scope" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "history" (TyCon "History"))))) ())
(DTypeSig true "openSession" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession"))))))
(DFunDef false "openSession" ((PVar "walk") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmOpenSession") (EVar "args"))) (ELam ((PVar "machine")) (ELet false (PVar "end") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "walk")) (EVar "None")) (EVar "omEmpty")) (ELit (LString "@repl-check"))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "ReplSession") (EVar "machine")) (EVar "omEmpty")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EApp (EVar "History") (EVar "walk")) (EVar "end")) (EVar "omEmpty")) (EListLit)) (EListLit))))))))
(DData Abstract "ReplInput" () ((variant "ReplInput" (ConNamed (field "prior" (TyCon "ReplSession")) (field "owner" (TyCon "String")) (field "resolved" (TyCon "History"))))) ())
(DTypeSig true "prepareInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput"))))))
(DFunDef false "prepareInput" ((PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoLet false false (PVar "owner") (EBinOp "++" (ELit (LString "@repl")) (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit))))) (DoLet false false (PVar "local") (EApp (EApp (EVar "inputDecls") (EVar "state")) (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EVar "parsed")))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EFieldAccess (EVar "h") "walk")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EVar "owner")) (EVar "local"))) (DoExpr (EMatch (EApp (EVar "resolvedModuleErrors") (EVar "m")) (arm (PList) () (EBlock (DoLet false false (PVar "known") (EMatch (EApp (EVar "resolvedExports") (EVar "m")) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EVar "exports")) (EFieldAccess (EVar "h") "known"))) (arm (PCon "None") () (EFieldAccess (EVar "h") "known")))) (DoLet false false (PVar "next") (ERecordUpdate (EVar "h") ((fa "known" (EVar "known")) (fa "past" (EBinOp "::" (EVar "m") (EFieldAccess (EVar "h") "past"))) (fa "keys" (EBinOp "::" (EVar "source") (EFieldAccess (EVar "h") "keys")))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ReplInput") (EVar "state")) (EVar "owner")) (EVar "next")))))) (arm (PVar "errors") () (EApp (EVar "Err") (EVar "errors")))))))
(DTypeSig true "inputOwner" (TyFun (TyCon "ReplInput") (TyCon "String")))
(DFunDef false "inputOwner" ((PVar "input")) (EFieldAccess (EVar "input") "owner"))
(DTypeSig true "inputProgram" (TyFun (TyCon "ReplInput") (TyCon "ResolvedProgram")))
(DFunDef false "inputProgram" ((PVar "input")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "input") "resolved")) (DoExpr (EApp (EApp (EVar "assembleResolved") (EFieldAccess (EVar "h") "walk")) (EApp (EVar "reverse") (EBinOp "::" (EFieldAccess (EVar "h") "terminal") (EFieldAccess (EVar "h") "past")))))))
(DTypeSig true "inputKeys" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "inputKeys" ((PVar "input")) (EApp (EVar "reverse") (EBinOp "::" (EVar "None") (EApp (EApp (EVar "map") (EVar "Some")) (EFieldAccess (EFieldAccess (EVar "input") "resolved") "keys")))))
(DTypeSig true "bindingScheme" (TyFun (TyCon "String") (TyFun (TyCon "ReplSession") (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "bindingScheme" ((PVar "name") (PVar "state")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "scheme"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "scope"))))
(DTypeSig true "sessionRows" (TyFun (TyCon "ReplSession") (TyCon "LinkedRows")))
(DFunDef false "sessionRows" ((PVar "state")) (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EVar "LinkedBinding") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "name")) (EFieldAccess (EVar "b") "owner")) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "M.values") (EFieldAccess (EVar "state") "symbols")))) (EListLit)) (EListLit)))
(DTypeSig true "loadInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "BytecodeObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram"))))))
(DFunDef false "loadInput" ((PVar "state") (PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EApp (EVar "vmLoadInput") (EFieldAccess (EVar "state") "machine")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "filterMap") (EApp (EVar "inputBinding") (EVar "state"))) (EFieldAccess (EVar "object") "references")))))))
(DTypeSig false "inputBinding" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Reference") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "VmValue"))))))
(DFunDef false "inputBinding" ((PVar "state") (PCon "GlobalImport" (PVar "owner") (PVar "name"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "symbols")) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "owner") (EVar "owner")))) (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name") (EFieldAccess (EVar "b") "savedValue")))) (arm PWild () (EVar "None"))))
(DFunDef false "inputBinding" (PWild PWild) (EVar "None"))
(DTypeSig true "acceptDeclarations" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))))
(DFunDef false "acceptDeclarations" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EFieldAccess (EVar "object") "moduleName") (EFieldAccess (EVar "input") "owner")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "compiled object belongs to a different REPL input"))))) (ELam (PWild) (ELet false (PVar "functions") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "object") "functions")) (ELet false (PVar "index") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "i") (PVar "ref"))) (EMatch (EVar "ref") (arm (PCon "GlobalDefinition" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "i")) (EVar "acc"))) (arm (PCon "BytecodeFunction" (PVar "target")) () (EMatch (EApp (EApp (EVar "A.get") (EVar "target")) (EVar "functions")) (arm (PCon "Some" (PVar "f")) ((GBool (EBinOp "&&" (EBinOp ">" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "argumentCount") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "f") "name")) (EVar "i")) (EVar "acc"))) (arm PWild () (EVar "acc")))) (arm PWild () (EVar "acc"))))) (ELet false (PVar "refs") (EApp (EApp (EApp (EVar "fold") (EVar "index")) (EVar "omEmpty")) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "references"))) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EVar "refs")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "no VM binding for ")) (EVar "name")))) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "liveCells") (EVar "name")) (EVar "scheme")))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "add a type annotation for '")) (EVar "name")) (ELit (LString "' before saving it"))))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Ok") (ETuple (EVar "name") (EVar "symbol") (EVar "scheme") (EVar "i"))))))))) (EVar "names"))) (ELam ((PVar "exports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EVar "state")) (EVar "object"))) (ELam ((PVar "program")) (ELet false (PVar "read") (ELam ((PTuple (PVar "name") (PVar "symbol") (PVar "scheme") (PVar "i"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmReadBinding") (EVar "program")) (EVar "i"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EVar "symbol")) (EVar "scheme")) (EVar "value"))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "read")) (EVar "exports"))) (ELam ((PVar "saved")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "fold") (EVar "install")) (ERecordUpdate (EVar "state") ((fa "history" (EFieldAccess (EVar "input") "resolved"))))) (EVar "saved"))))))))))))))))))
(DTypeSig false "install" (TyFun (TyCon "ReplSession") (TyFun (TyTuple (TyCon "String") (TyCon "Binding")) (TyCon "ReplSession"))))
(DFunDef false "install" ((PVar "current") (PTuple (PVar "name") (PVar "b"))) (ERecordUpdate (EVar "current") ((fa "symbols" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "name")) (EVar "b")) (EFieldAccess (EVar "current") "symbols"))) (fa "scope" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "b")) (EFieldAccess (EVar "current") "scope"))))))
(DTypeSig true "inputDecls" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "inputDecls" ((PVar "state") (PVar "local")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "methods")) (EApp (EVar "declaredValueSets") (EVar "local"))) (DoLet false true (PVar "add") (ELam ((PVar "grouped")) (ELam ((PVar "name")) (ELam ((PVar "binding")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EVar "grouped") (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EAnnot (EVar "binding") (TyCon "Binding")) "owner")) (EListLit (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None")))) (EVar "grouped"))))))) (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "name") (PVar "b") (PVar "acc")) (EApp (EApp (EApp (EVar "add") (EVar "acc")) (EVar "name")) (EVar "b")))) (EVar "omEmpty")) (EFieldAccess (EVar "state") "scope"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "owner") (PVar "members") (PVar "ds")) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EListLit (EVar "owner"))) (EVar "members"))) (EVar "noDeclLoc")) (EVar "ds")))) (EListLit)) (EVar "grouped"))) (DoExpr (EBinOp "++" (EVar "imported") (EApp (EApp (EVar "map") (EVar "exportValue")) (EVar "local"))))))
(DTypeSig false "exportValue" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "exportValue" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "True")) (EVar "name")) (EVar "ty")) (EVar "loc")))
(DFunDef false "exportValue" ((PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") (PVar "loc") (PVar "id"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "loc")) (EVar "id")))
(DFunDef false "exportValue" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "True")) (EVar "binds")))
(DFunDef false "exportValue" ((PCon "DAttrib" (PVar "attr") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attr")) (EApp (EVar "exportValue") (EVar "d"))))
(DFunDef false "exportValue" ((PAs "d" (POr (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild) (PRec "DInterface" () false) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UsePath" true) (mem "UseMember" true) (mem "noDeclLoc" false))))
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
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "liveCells" false))))
(DUse false (UseAlias ("map") "M"))
(DData Private "Binding" () ((variant "Binding" (ConNamed (field "owner" (TyCon "String")) (field "name" (TyCon "String")) (field "scheme" (TyCon "PubScheme")) (field "savedValue" (TyCon "VmValue"))))) ())
(DData Private "History" () ((variant "History" (ConNamed (field "walk" (TyCon "ResolveWalk")) (field "terminal" (TyCon "ResolvedModule")) (field "known" (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))) (field "past" (TyApp (TyCon "List") (TyCon "ResolvedModule"))) (field "keys" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Abstract "ReplSession" () ((variant "ReplSession" (ConNamed (field "machine" (TyCon "VmSession")) (field "symbols" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "scope" (TyApp (TyCon "OrdMap") (TyCon "Binding"))) (field "history" (TyCon "History"))))) ())
(DTypeSig true "openSession" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession"))))))
(DFunDef false "openSession" ((PVar "walk") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmOpenSession") (EVar "args"))) (ELam ((PVar "machine")) (ELet false (PVar "end") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "walk")) (EVar "None")) (EVar "omEmpty")) (ELit (LString "@repl-check"))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "ReplSession") (EVar "machine")) (EVar "omEmpty")) (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EApp (EVar "History") (EVar "walk")) (EVar "end")) (EVar "omEmpty")) (EListLit)) (EListLit))))))))
(DData Abstract "ReplInput" () ((variant "ReplInput" (ConNamed (field "prior" (TyCon "ReplSession")) (field "owner" (TyCon "String")) (field "resolved" (TyCon "History"))))) ())
(DTypeSig true "prepareInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "ResError"))) (TyCon "ReplInput"))))))
(DFunDef false "prepareInput" ((PVar "state") (PVar "source") (PVar "parsed")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "state") "history")) (DoLet false false (PVar "owner") (EBinOp "++" (ELit (LString "@repl")) (EApp (EVar "intToString") (EApp (EVar "freshModuleSerial") (ELit LUnit))))) (DoLet false false (PVar "local") (EApp (EApp (EVar "inputDecls") (EVar "state")) (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EVar "parsed")))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EFieldAccess (EVar "h") "walk")) (EVar "None")) (EFieldAccess (EVar "h") "known")) (EVar "owner")) (EVar "local"))) (DoExpr (EMatch (EApp (EVar "resolvedModuleErrors") (EVar "m")) (arm (PList) () (EBlock (DoLet false false (PVar "known") (EMatch (EApp (EVar "resolvedExports") (EVar "m")) (arm (PCon "Some" (PVar "exports")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EVar "exports")) (EFieldAccess (EVar "h") "known"))) (arm (PCon "None") () (EFieldAccess (EVar "h") "known")))) (DoLet false false (PVar "next") (ERecordUpdate (EVar "h") ((fa "known" (EVar "known")) (fa "past" (EBinOp "::" (EVar "m") (EFieldAccess (EVar "h") "past"))) (fa "keys" (EBinOp "::" (EVar "source") (EFieldAccess (EVar "h") "keys")))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ReplInput") (EVar "state")) (EVar "owner")) (EVar "next")))))) (arm (PVar "errors") () (EApp (EVar "Err") (EVar "errors")))))))
(DTypeSig true "inputOwner" (TyFun (TyCon "ReplInput") (TyCon "String")))
(DFunDef false "inputOwner" ((PVar "input")) (EFieldAccess (EVar "input") "owner"))
(DTypeSig true "inputProgram" (TyFun (TyCon "ReplInput") (TyCon "ResolvedProgram")))
(DFunDef false "inputProgram" ((PVar "input")) (EBlock (DoLet false false (PVar "h") (EFieldAccess (EVar "input") "resolved")) (DoExpr (EApp (EApp (EVar "assembleResolved") (EFieldAccess (EVar "h") "walk")) (EApp (EVar "reverse") (EBinOp "::" (EFieldAccess (EVar "h") "terminal") (EFieldAccess (EVar "h") "past")))))))
(DTypeSig true "inputKeys" (TyFun (TyCon "ReplInput") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "inputKeys" ((PVar "input")) (EApp (EVar "reverse") (EBinOp "::" (EVar "None") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EFieldAccess (EFieldAccess (EVar "input") "resolved") "keys")))))
(DTypeSig true "bindingScheme" (TyFun (TyCon "String") (TyFun (TyCon "ReplSession") (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "bindingScheme" ((PVar "name") (PVar "state")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "scheme"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "scope"))))
(DTypeSig true "sessionRows" (TyFun (TyCon "ReplSession") (TyCon "LinkedRows")))
(DFunDef false "sessionRows" ((PVar "state")) (EApp (EApp (EApp (EVar "linkedRowsOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EApp (EVar "LinkedBinding") (EFieldAccess (EAnnot (EVar "b") (TyCon "Binding")) "name")) (EFieldAccess (EVar "b") "owner")) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "M.values") (EFieldAccess (EVar "state") "symbols")))) (EListLit)) (EListLit)))
(DTypeSig true "loadInput" (TyFun (TyCon "ReplSession") (TyFun (TyCon "BytecodeObject") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram"))))))
(DFunDef false "loadInput" ((PVar "state") (PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EApp (EVar "vmLoadInput") (EFieldAccess (EVar "state") "machine")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "inputBinding") (EVar "state"))) (EFieldAccess (EVar "object") "references")))))))
(DTypeSig false "inputBinding" (TyFun (TyCon "ReplSession") (TyFun (TyCon "Reference") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "VmValue"))))))
(DFunDef false "inputBinding" ((PVar "state") (PCon "GlobalImport" (PVar "owner") (PVar "name"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "symbols")) (arm (PCon "Some" (PVar "b")) ((GBool (EBinOp "==" (EFieldAccess (EVar "b") "owner") (EVar "owner")))) (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name") (EFieldAccess (EVar "b") "savedValue")))) (arm PWild () (EVar "None"))))
(DFunDef false "inputBinding" (PWild PWild) (EVar "None"))
(DTypeSig true "acceptDeclarations" (TyFun (TyCon "ReplInput") (TyFun (TyCon "BytecodeObject") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ReplSession")))))))
(DFunDef false "acceptDeclarations" ((PVar "input") (PVar "object") (PVar "names")) (ELet false (PVar "state") (EFieldAccess (EVar "input") "prior") (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EFieldAccess (EVar "object") "moduleName") (EFieldAccess (EVar "input") "owner")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "compiled object belongs to a different REPL input"))))) (ELam (PWild) (ELet false (PVar "functions") (EApp (EVar "arrayFromList") (EFieldAccess (EVar "object") "functions")) (ELet false (PVar "index") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "i") (PVar "ref"))) (EMatch (EVar "ref") (arm (PCon "GlobalDefinition" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "i")) (EVar "acc"))) (arm (PCon "BytecodeFunction" (PVar "target")) () (EMatch (EApp (EApp (EVar "A.get") (EVar "target")) (EVar "functions")) (arm (PCon "Some" (PVar "f")) ((GBool (EBinOp "&&" (EBinOp ">" (EFieldAccess (EAnnot (EVar "f") (TyCon "FunctionCode")) "argumentCount") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "f") "captureCount") (ELit (LInt 0)))))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "f") "name")) (EVar "i")) (EVar "acc"))) (arm PWild () (EVar "acc")))) (arm PWild () (EVar "acc"))))) (ELet false (PVar "refs") (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "index")) (EVar "omEmpty")) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "references"))) (ELet false (PVar "owner") (EFieldAccess (EVar "object") "moduleName") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (EBlock (DoLet false false (PVar "symbol") (EApp (EApp (EVar "mangledName") (EVar "owner")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EVar "refs")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "no VM binding for ")) (EVar "name")))) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "liveCells") (EVar "name")) (EVar "scheme")))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "add a type annotation for '")) (EVar "name")) (ELit (LString "' before saving it"))))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Ok") (ETuple (EVar "name") (EVar "symbol") (EVar "scheme") (EVar "i"))))))))) (EVar "names"))) (ELam ((PVar "exports")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "loadInput") (EVar "state")) (EVar "object"))) (ELam ((PVar "program")) (ELet false (PVar "read") (ELam ((PTuple (PVar "name") (PVar "symbol") (PVar "scheme") (PVar "i"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmReadBinding") (EVar "program")) (EVar "i"))) (ELam ((PVar "value")) (EApp (EVar "Ok") (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EVar "Binding") (EVar "owner")) (EVar "symbol")) (EVar "scheme")) (EVar "value"))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "read")) (EVar "exports"))) (ELam ((PVar "saved")) (EApp (EVar "Ok") (EApp (EApp (EApp (EMethodRef "fold") (EVar "install")) (ERecordUpdate (EVar "state") ((fa "history" (EFieldAccess (EVar "input") "resolved"))))) (EVar "saved"))))))))))))))))))
(DTypeSig false "install" (TyFun (TyCon "ReplSession") (TyFun (TyTuple (TyCon "String") (TyCon "Binding")) (TyCon "ReplSession"))))
(DFunDef false "install" ((PVar "current") (PTuple (PVar "name") (PVar "b"))) (ERecordUpdate (EVar "current") ((fa "symbols" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "name")) (EVar "b")) (EFieldAccess (EVar "current") "symbols"))) (fa "scope" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "b")) (EFieldAccess (EVar "current") "scope"))))))
(DTypeSig true "inputDecls" (TyFun (TyCon "ReplSession") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "inputDecls" ((PVar "state") (PVar "local")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "methods")) (EApp (EVar "declaredValueSets") (EVar "local"))) (DoLet false true (PVar "add") (ELam ((PVar "grouped")) (ELam ((PVar "name")) (ELam ((PVar "binding")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "values")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "methods"))) (EVar "grouped") (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EFieldAccess (EAnnot (EVar "binding") (TyCon "Binding")) "owner")) (EListLit (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "name")) (EVar "False")) (EVar "noDeclLoc")) (EVar "None")))) (EVar "grouped"))))))) (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "name") (PVar "b") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "add") (EVar "acc")) (EVar "name")) (EVar "b")))) (EVar "omEmpty")) (EFieldAccess (EVar "state") "scope"))) (DoLet false false (PVar "imported") (EApp (EApp (EApp (EVar "M.foldrWithKey") (ELam ((PVar "owner") (PVar "members") (PVar "ds")) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseGroup") (EListLit (EVar "owner"))) (EVar "members"))) (EVar "noDeclLoc")) (EVar "ds")))) (EListLit)) (EVar "grouped"))) (DoExpr (EBinOp "++" (EVar "imported") (EApp (EApp (EMethodRef "map") (EVar "exportValue")) (EVar "local"))))))
(DTypeSig false "exportValue" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "exportValue" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "DTypeSig") (EVar "True")) (EVar "name")) (EVar "ty")) (EVar "loc")))
(DFunDef false "exportValue" ((PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") (PVar "loc") (PVar "id"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "True")) (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "loc")) (EVar "id")))
(DFunDef false "exportValue" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "True")) (EVar "binds")))
(DFunDef false "exportValue" ((PCon "DAttrib" (PVar "attr") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attr")) (EApp (EVar "exportValue") (EVar "d"))))
(DFunDef false "exportValue" ((PAs "d" (POr (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild) (PRec "DInterface" () false) (PRec "DImpl" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
