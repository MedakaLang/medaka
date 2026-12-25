# META
source_lines=213
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{
  EmitState, EmitFault(..), reference, constructorConstant
}
import backend.bc_object.{Reference(..), FunctionCode(..)}
import backend.runtime_layout.{reservedTypeBase}
import backend.bc_asm.{AsmItem(..), AsmOperand(..), assemble}
import ir.constructor_facts.{
  ConstructorFacts, declaredCtorArity, declaredCtorOrdinal
}
import ir.core_ir.{DeclFacts}
import frontend.runtime_constructors.{
  namedRuntimeCtor, runtimeCtorFact, runtimeOwnerWord, RuntimeOwner(..)
}
import types.symbol_origins.{SymbolOrigin(..)}
import support.symbol_encoding.{encodeComponent}
import map as M
import string.{stripPrefix, contains}

constructorIdentity : String ->
  DeclFacts ->
  String ->
  String ->
  Result EmitFault (String, String)
constructorIdentity moduleName facts owner name =
  let origin = do
    origins <- facts.factSymbolOrigins
    constructors <- M.get owner origins.constructors
    M.get name constructors
  match origin
    Some (SingleOrigin original) if not (contains "." owner) =>
      Ok (owner, original)
    Some (SingleOrigin original) if moduleName /= ""
      && moduleName /= "core" => match stripPrefix (moduleName ++ ".") owner
      Some local if local /= "" => Ok (local, original)
      _ => Err (EmitFault name "constructor has no supported local origin")
    Some (ModuleOrigin declared original) if declared == moduleName =>
      if declared == "core" then
        if contains "." owner then
          Err (EmitFault name "core constructor owner must be unqualified")
        else
          Ok (owner, original)
      else match stripPrefix (declared ++ ".") owner
        Some local if local /= "" => Ok (local, original)
        _ =>
          Err
            (EmitFault
              name
              "constructor owner disagrees with its module origin")
    _ => Err (EmitFault name "constructor has no supported local origin")

isRuntime : String -> String -> Bool
isRuntime owner name = match namedRuntimeCtor name
  Some id => runtimeOwnerWord (runtimeCtorFact id).owner == Some owner
  None => False

programConstructorIdentity : String ->
  DeclFacts ->
  String ->
  String ->
  Result EmitFault (String, String)
programConstructorIdentity artifact facts owner name = do
  let origin = do
    origins <- facts.factSymbolOrigins
    constructors <- M.get owner origins.constructors
    M.get name constructors
  let source = match origin
    Some (ModuleOrigin declared _) => declared
    _ => artifact
  (_, original) <- constructorIdentity source facts owner name
  Ok (owner, original)

export
reserveConstructors : EmitState ->
  String ->
  DeclFacts ->
  ConstructorFacts ->
  M.Map String Int ->
  Result EmitFault Unit
reserveConstructors = reserveCtorSet False

export
reserveProgramConstructors : EmitState ->
  String ->
  DeclFacts ->
  ConstructorFacts ->
  M.Map String Int ->
  Result EmitFault Unit
reserveProgramConstructors = reserveCtorSet True

reserveCtorSet : Bool ->
  EmitState ->
  String ->
  DeclFacts ->
  ConstructorFacts ->
  M.Map String Int ->
  Result EmitFault Unit
reserveCtorSet whole state mid facts plan identities = go empty rows
  where
    rows = M.entries plan.owners
    go _ [] = Ok ()
    go types ((name, owner) :: rest) =
      if isRuntime owner name then
        go types rest
      else if name == "Some" || name == "None" then
        -- `fieldRead` and the VM know a `Some` by its name
        Err
          (EmitFault
            name
            "a type other than `Option` declares an `Option` constructor name")
      else do
        let identify =
          if whole then programConstructorIdentity else constructorIdentity
        (typeName, constructorName) <- identify mid facts owner name
        arity <- match declaredCtorArity plan name
          Some arity => Ok arity
          None => Err (EmitFault name "constructor has no declared arity")
        ordinal <- match declaredCtorOrdinal plan name
          Some ordinal => Ok ordinal
          None => Err (EmitFault name "constructor has no declared ordinal")
        match M.get typeName types
          Some (previous, _) if previous /= owner =>
            Err
              (EmitFault
                name
                "distinct constructor owners normalize to the same type identity")
          _ => Ok ()
        identity <- match M.get owner identities
          Some id if id > 0 && id < reservedTypeBase => Ok id
          _ => Err (EmitFault owner "missing or invalid planned type identity")
        let typeRef = match M.get typeName types
          Some (_, index) => index
          None => reference state (TypeDefinition mid typeName identity)
        let ctorRef =
          reference
            state
            (ConstructorReference typeRef constructorName ordinal arity)
        let constant = constructorConstant state ctorRef
        let _ =
          state.constructors :=
            M.insert name (constant, arity) !state.constructors
        go (M.insert typeName (owner, typeRef) types) rest

-- Declared constructor ownership wins over the runtime-name fallback.
-- Bool and List retain their dedicated value and instruction representations.
export
constructorInfo : EmitState -> String -> Option (Int, Int)
constructorInfo state name = match M.get name !state.constructors
  Some info => Some info
  None => do
    id <- namedRuntimeCtor name
    let fact = runtimeCtorFact id
    owner <- match fact.owner
      RuntimeOption | RuntimeResult | RuntimeOrdering =>
        runtimeOwnerWord fact.owner
      RuntimeList | RuntimeBool | RuntimeTuple _ => None
    let typeRef = reference state (TypeReference "core" owner)
    let ctorRef =
      reference
        state
        (ConstructorReference typeRef name fact.ordinal fact.arity)
    let constant = constructorConstant state ctorRef
    let info = (constant, fact.arity)
    let _ = state.constructors := M.insert name info !state.constructors
    Some info

-- The instruction that reads field `ordinal` of a value matched as constructor
-- `name`. A `Some` has no cell (compiler/RUNTIME-DESIGN.md §8.8), so its payload
-- is not a field of one.
export
fieldRead : String -> Int -> (Int, List Int)
fieldRead "Some" _ = (119, [])
fieldRead _ ordinal = (16, [ordinal])

-- A constructor used as a value has an ordinary bytecode function entry. The
-- wrapper is created once on demand, so unused constructors add no code.
export
constructorFunction : EmitState -> String -> Int -> Int -> Result EmitFault Int
constructorFunction state name constant arity = constructorWrapper
  state
  name
  arity
  [Emit 11 [Immediate constant, Immediate arity]]

export
consFunction : EmitState -> Result EmitFault Int
consFunction state = constructorWrapper state "Cons" 2 [Emit 13 []]

constructorWrapper : EmitState ->
  String ->
  Int ->
  List AsmItem ->
  Result EmitFault Int
constructorWrapper state name arity body = match M.get name !state.globals
  Some (index, _) => Ok index
  None => do
    let items =
      map (i => Emit 1 [Immediate i]) [0..arity] ++ body ++ [Emit 35 []]
    assembled <- match assemble items []
      Ok code => Ok code
      Err fault => Err (EmitFault name (display fault))
    let index = !state.nextFunction
    let _ = state.nextFunction := index + 1
    let code =
      FunctionCode
        ("<constructor:" ++ encodeComponent name ++ ">")
        arity
        arity
        0
        assembled.code
    let _ = state.functions := M.insert index code !state.functions
    let refIndex = reference state (BytecodeFunction index)
    let _ = state.globals := M.insert name (refIndex, arity) !state.globals
    Ok refIndex
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "EmitFault" true) (mem "reference" false) (mem "constructorConstant" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true) (mem "FunctionCode" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "reservedTypeBase" false))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true) (mem "assemble" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "declaredCtorOrdinal" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "DeclFacts" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false) (mem "runtimeOwnerWord" false) (mem "RuntimeOwner" true))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false) (mem "contains" false))))
(DTypeSig false "constructorIdentity" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "constructorIdentity" ((PVar "moduleName") (PVar "facts") (PVar "owner") (PVar "name")) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors"))) (ELam ((PVar "constructors")) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "constructors"))))))) (DoExpr (EMatch (EVar "origin") (arm (PCon "Some" (PCon "SingleOrigin" (PVar "original"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "owner"))))) (EApp (EVar "Ok") (ETuple (EVar "owner") (EVar "original")))) (arm (PCon "Some" (PCon "SingleOrigin" (PVar "original"))) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "moduleName") (ELit (LString ""))) (EBinOp "/=" (EVar "moduleName") (ELit (LString "core")))))) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EVar "moduleName") (ELit (LString ".")))) (EVar "owner")) (arm (PCon "Some" (PVar "local")) ((GBool (EBinOp "/=" (EVar "local") (ELit (LString ""))))) (EApp (EVar "Ok") (ETuple (EVar "local") (EVar "original")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor has no supported local origin"))))))) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "declared") (PVar "original"))) ((GBool (EBinOp "==" (EVar "declared") (EVar "moduleName")))) (EIf (EBinOp "==" (EVar "declared") (ELit (LString "core"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "owner")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "core constructor owner must be unqualified")))) (EApp (EVar "Ok") (ETuple (EVar "owner") (EVar "original")))) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EVar "declared") (ELit (LString ".")))) (EVar "owner")) (arm (PCon "Some" (PVar "local")) ((GBool (EBinOp "/=" (EVar "local") (ELit (LString ""))))) (EApp (EVar "Ok") (ETuple (EVar "local") (EVar "original")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor owner disagrees with its module origin")))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor has no supported local origin")))))))))
(DTypeSig false "isRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isRuntime" ((PVar "owner") (PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EBinOp "==" (EApp (EVar "runtimeOwnerWord") (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner")) (EApp (EVar "Some") (EVar "owner")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "programConstructorIdentity" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "programConstructorIdentity" ((PVar "artifact") (PVar "facts") (PVar "owner") (PVar "name")) (ELet false (PVar "origin") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors"))) (ELam ((PVar "constructors")) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "constructors")))))) (ELet false (PVar "source") (EMatch (EVar "origin") (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "declared") PWild)) () (EVar "declared")) (arm PWild () (EVar "artifact"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "constructorIdentity") (EVar "source")) (EVar "facts")) (EVar "owner")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "original")) () (EApp (EVar "Ok") (ETuple (EVar "owner") (EVar "original"))))))))))
(DTypeSig true "reserveConstructors" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "reserveConstructors" () (EApp (EVar "reserveCtorSet") (EVar "False")))
(DTypeSig true "reserveProgramConstructors" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "reserveProgramConstructors" () (EApp (EVar "reserveCtorSet") (EVar "True")))
(DTypeSig false "reserveCtorSet" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "reserveCtorSet" ((PVar "whole") (PVar "state") (PVar "mid") (PVar "facts") (PVar "plan") (PVar "identities")) (ELetGroup ((lgb "rows" (clause () (EApp (EVar "M.entries") (EFieldAccess (EVar "plan") "owners")))) (lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "types") (PCons (PTuple (PVar "name") (PVar "owner")) (PVar "rest"))) (EIf (EApp (EApp (EVar "isRuntime") (EVar "owner")) (EVar "name")) (EApp (EApp (EVar "go") (EVar "types")) (EVar "rest")) (EIf (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "Some"))) (EBinOp "==" (EVar "name") (ELit (LString "None")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "a type other than `Option` declares an `Option` constructor name")))) (ELet false (PVar "identify") (EIf (EVar "whole") (EVar "programConstructorIdentity") (EVar "constructorIdentity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "identify") (EVar "mid")) (EVar "facts")) (EVar "owner")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "typeName") (PVar "constructorName")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "declaredCtorArity") (EVar "plan")) (EVar "name")) (arm (PCon "Some" (PVar "arity")) () (EApp (EVar "Ok") (EVar "arity"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor has no declared arity"))))))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "declaredCtorOrdinal") (EVar "plan")) (EVar "name")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EVar "Ok") (EVar "ordinal"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor has no declared ordinal"))))))) (ELam ((PVar "ordinal")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "typeName")) (EVar "types")) (arm (PCon "Some" (PTuple (PVar "previous") PWild)) ((GBool (EBinOp "/=" (EVar "previous") (EVar "owner")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "distinct constructor owners normalize to the same type identity"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "identities")) (arm (PCon "Some" (PVar "id")) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "id") (ELit (LInt 0))) (EBinOp "<" (EVar "id") (EVar "reservedTypeBase"))))) (EApp (EVar "Ok") (EVar "id"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "owner")) (ELit (LString "missing or invalid planned type identity"))))))) (ELam ((PVar "identity")) (ELet false (PVar "typeRef") (EMatch (EApp (EApp (EVar "M.get") (EVar "typeName")) (EVar "types")) (arm (PCon "Some" (PTuple PWild (PVar "index"))) () (EVar "index")) (arm (PCon "None") () (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EVar "TypeDefinition") (EVar "mid")) (EVar "typeName")) (EVar "identity"))))) (ELet false (PVar "ctorRef") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EVar "ConstructorReference") (EVar "typeRef")) (EVar "constructorName")) (EVar "ordinal")) (EVar "arity"))) (ELet false (PVar "constant") (EApp (EApp (EVar "constructorConstant") (EVar "state")) (EVar "ctorRef")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "constructors")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ETuple (EVar "constant") (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "constructors")))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "typeName")) (ETuple (EVar "owner") (EVar "typeRef"))) (EVar "types"))) (EVar "rest")))))))))))))))))))))))) (EApp (EApp (EVar "go") (EVar "empty")) (EVar "rows"))))
(DTypeSig true "constructorInfo" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "constructorInfo" ((PVar "state") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors"))) (arm (PCon "Some" (PVar "info")) () (EApp (EVar "Some") (EVar "info"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "namedRuntimeCtor") (EVar "name"))) (ELam ((PVar "id")) (ELet false (PVar "fact") (EApp (EVar "runtimeCtorFact") (EVar "id")) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "fact") "owner") (arm (POr (PCon "RuntimeOption") (PCon "RuntimeResult") (PCon "RuntimeOrdering")) () (EApp (EVar "runtimeOwnerWord") (EFieldAccess (EVar "fact") "owner"))) (arm (POr (PCon "RuntimeList") (PCon "RuntimeBool") (PCon "RuntimeTuple" PWild)) () (EVar "None")))) (ELam ((PVar "owner")) (ELet false (PVar "typeRef") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EVar "TypeReference") (ELit (LString "core"))) (EVar "owner"))) (ELet false (PVar "ctorRef") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EVar "ConstructorReference") (EVar "typeRef")) (EVar "name")) (EFieldAccess (EVar "fact") "ordinal")) (EFieldAccess (EVar "fact") "arity"))) (ELet false (PVar "constant") (EApp (EApp (EVar "constructorConstant") (EVar "state")) (EVar "ctorRef")) (ELet false (PVar "info") (ETuple (EVar "constant") (EFieldAccess (EVar "fact") "arity")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "constructors")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "info")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors")))) (EApp (EVar "Some") (EVar "info")))))))))))))))
(DTypeSig true "fieldRead" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "fieldRead" ((PLit (LString "Some")) PWild) (ETuple (ELit (LInt 119)) (EListLit)))
(DFunDef false "fieldRead" (PWild (PVar "ordinal")) (ETuple (ELit (LInt 16)) (EListLit (EVar "ordinal"))))
(DTypeSig true "constructorFunction" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int")))))))
(DFunDef false "constructorFunction" ((PVar "state") (PVar "name") (PVar "constant") (PVar "arity")) (EApp (EApp (EApp (EApp (EVar "constructorWrapper") (EVar "state")) (EVar "name")) (EVar "arity")) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 11))) (EListLit (EApp (EVar "Immediate") (EVar "constant")) (EApp (EVar "Immediate") (EVar "arity")))))))
(DTypeSig true "consFunction" (TyFun (TyCon "EmitState") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))
(DFunDef false "consFunction" ((PVar "state")) (EApp (EApp (EApp (EApp (EVar "constructorWrapper") (EVar "state")) (ELit (LString "Cons"))) (ELit (LInt 2))) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 13))) (EListLit)))))
(DTypeSig false "constructorWrapper" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int")))))))
(DFunDef false "constructorWrapper" ((PVar "state") (PVar "name") (PVar "arity") (PVar "body")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (arm (PCon "Some" (PTuple (PVar "index") PWild)) () (EApp (EVar "Ok") (EVar "index"))) (arm (PCon "None") () (ELet false (PVar "items") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "Emit") (ELit (LInt 1))) (EListLit (EApp (EVar "Immediate") (EVar "i")))))) (ERangeList (ELit (LInt 0)) (EVar "arity") false)) (EVar "body")) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 35))) (EListLit)))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EVar "items")) (EListLit)) (arm (PCon "Ok" (PVar "code")) () (EApp (EVar "Ok") (EVar "code"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EVar "display") (EVar "fault"))))))) (ELam ((PVar "assembled")) (ELet false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (ELet false (PVar "code") (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EBinOp "++" (EBinOp "++" (ELit (LString "<constructor:")) (EApp (EVar "encodeComponent") (EVar "name"))) (ELit (LString ">")))) (EVar "arity")) (EVar "arity")) (ELit (LInt 0))) (EFieldAccess (EVar "assembled") "code")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.insert") (EVar "index")) (EVar "code")) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (ELet false (PVar "refIndex") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "BytecodeFunction") (EVar "index"))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ETuple (EVar "refIndex") (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))) (EApp (EVar "Ok") (EVar "refIndex"))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "EmitFault" true) (mem "reference" false) (mem "constructorConstant" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true) (mem "FunctionCode" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "reservedTypeBase" false))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true) (mem "assemble" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "declaredCtorOrdinal" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "DeclFacts" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false) (mem "runtimeOwnerWord" false) (mem "RuntimeOwner" true))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodeComponent" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false) (mem "contains" false))))
(DTypeSig false "constructorIdentity" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "constructorIdentity" ((PVar "moduleName") (PVar "facts") (PVar "owner") (PVar "name")) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors"))) (ELam ((PVar "constructors")) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "constructors"))))))) (DoExpr (EMatch (EVar "origin") (arm (PCon "Some" (PCon "SingleOrigin" (PVar "original"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "owner"))))) (EApp (EVar "Ok") (ETuple (EVar "owner") (EVar "original")))) (arm (PCon "Some" (PCon "SingleOrigin" (PVar "original"))) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "moduleName") (ELit (LString ""))) (EBinOp "/=" (EVar "moduleName") (ELit (LString "core")))))) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EVar "moduleName") (ELit (LString ".")))) (EVar "owner")) (arm (PCon "Some" (PVar "local")) ((GBool (EBinOp "/=" (EVar "local") (ELit (LString ""))))) (EApp (EVar "Ok") (ETuple (EVar "local") (EVar "original")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor has no supported local origin"))))))) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "declared") (PVar "original"))) ((GBool (EBinOp "==" (EVar "declared") (EVar "moduleName")))) (EIf (EBinOp "==" (EVar "declared") (ELit (LString "core"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "owner")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "core constructor owner must be unqualified")))) (EApp (EVar "Ok") (ETuple (EVar "owner") (EVar "original")))) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EVar "declared") (ELit (LString ".")))) (EVar "owner")) (arm (PCon "Some" (PVar "local")) ((GBool (EBinOp "/=" (EVar "local") (ELit (LString ""))))) (EApp (EVar "Ok") (ETuple (EVar "local") (EVar "original")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor owner disagrees with its module origin")))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor has no supported local origin")))))))))
(DTypeSig false "isRuntime" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isRuntime" ((PVar "owner") (PVar "name")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PVar "id")) () (EBinOp "==" (EApp (EVar "runtimeOwnerWord") (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "id")) "owner")) (EApp (EVar "Some") (EVar "owner")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "programConstructorIdentity" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "programConstructorIdentity" ((PVar "artifact") (PVar "facts") (PVar "owner") (PVar "name")) (ELet false (PVar "origin") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors"))) (ELam ((PVar "constructors")) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "constructors")))))) (ELet false (PVar "source") (EMatch (EVar "origin") (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "declared") PWild)) () (EVar "declared")) (arm PWild () (EVar "artifact"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "constructorIdentity") (EVar "source")) (EVar "facts")) (EVar "owner")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "original")) () (EApp (EVar "Ok") (ETuple (EVar "owner") (EVar "original"))))))))))
(DTypeSig true "reserveConstructors" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "reserveConstructors" () (EApp (EVar "reserveCtorSet") (EVar "False")))
(DTypeSig true "reserveProgramConstructors" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "reserveProgramConstructors" () (EApp (EVar "reserveCtorSet") (EVar "True")))
(DTypeSig false "reserveCtorSet" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyCon "ConstructorFacts") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "reserveCtorSet" ((PVar "whole") (PVar "state") (PVar "mid") (PVar "facts") (PVar "plan") (PVar "identities")) (ELetGroup ((lgb "rows" (clause () (EApp (EVar "M.entries") (EFieldAccess (EVar "plan") "owners")))) (lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "types") (PCons (PTuple (PVar "name") (PVar "owner")) (PVar "rest"))) (EIf (EApp (EApp (EVar "isRuntime") (EVar "owner")) (EVar "name")) (EApp (EApp (EVar "go") (EVar "types")) (EVar "rest")) (EIf (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "Some"))) (EBinOp "==" (EVar "name") (ELit (LString "None")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "a type other than `Option` declares an `Option` constructor name")))) (ELet false (PVar "identify") (EIf (EVar "whole") (EVar "programConstructorIdentity") (EVar "constructorIdentity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "identify") (EVar "mid")) (EVar "facts")) (EVar "owner")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "typeName") (PVar "constructorName")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "declaredCtorArity") (EVar "plan")) (EVar "name")) (arm (PCon "Some" (PVar "arity")) () (EApp (EVar "Ok") (EVar "arity"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor has no declared arity"))))))) (ELam ((PVar "arity")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "declaredCtorOrdinal") (EVar "plan")) (EVar "name")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EVar "Ok") (EVar "ordinal"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "constructor has no declared ordinal"))))))) (ELam ((PVar "ordinal")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "typeName")) (EVar "types")) (arm (PCon "Some" (PTuple (PVar "previous") PWild)) ((GBool (EBinOp "/=" (EVar "previous") (EVar "owner")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "distinct constructor owners normalize to the same type identity"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "identities")) (arm (PCon "Some" (PVar "id")) ((GBool (EBinOp "&&" (EBinOp ">" (EVar "id") (ELit (LInt 0))) (EBinOp "<" (EVar "id") (EVar "reservedTypeBase"))))) (EApp (EVar "Ok") (EVar "id"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "owner")) (ELit (LString "missing or invalid planned type identity"))))))) (ELam ((PVar "identity")) (ELet false (PVar "typeRef") (EMatch (EApp (EApp (EVar "M.get") (EVar "typeName")) (EVar "types")) (arm (PCon "Some" (PTuple PWild (PVar "index"))) () (EMethodRef "index")) (arm (PCon "None") () (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EVar "TypeDefinition") (EVar "mid")) (EVar "typeName")) (EVar "identity"))))) (ELet false (PVar "ctorRef") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EVar "ConstructorReference") (EVar "typeRef")) (EVar "constructorName")) (EVar "ordinal")) (EVar "arity"))) (ELet false (PVar "constant") (EApp (EApp (EVar "constructorConstant") (EVar "state")) (EVar "ctorRef")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "constructors")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ETuple (EVar "constant") (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "constructors")))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "typeName")) (ETuple (EVar "owner") (EVar "typeRef"))) (EVar "types"))) (EVar "rest")))))))))))))))))))))))) (EApp (EApp (EVar "go") (EMethodRef "empty")) (EVar "rows"))))
(DTypeSig true "constructorInfo" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "constructorInfo" ((PVar "state") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors"))) (arm (PCon "Some" (PVar "info")) () (EApp (EVar "Some") (EVar "info"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "namedRuntimeCtor") (EVar "name"))) (ELam ((PVar "id")) (ELet false (PVar "fact") (EApp (EVar "runtimeCtorFact") (EVar "id")) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "fact") "owner") (arm (POr (PCon "RuntimeOption") (PCon "RuntimeResult") (PCon "RuntimeOrdering")) () (EApp (EVar "runtimeOwnerWord") (EFieldAccess (EVar "fact") "owner"))) (arm (POr (PCon "RuntimeList") (PCon "RuntimeBool") (PCon "RuntimeTuple" PWild)) () (EVar "None")))) (ELam ((PVar "owner")) (ELet false (PVar "typeRef") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EVar "TypeReference") (ELit (LString "core"))) (EVar "owner"))) (ELet false (PVar "ctorRef") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EVar "ConstructorReference") (EVar "typeRef")) (EVar "name")) (EFieldAccess (EVar "fact") "ordinal")) (EFieldAccess (EVar "fact") "arity"))) (ELet false (PVar "constant") (EApp (EApp (EVar "constructorConstant") (EVar "state")) (EVar "ctorRef")) (ELet false (PVar "info") (ETuple (EVar "constant") (EFieldAccess (EVar "fact") "arity")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "constructors")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "info")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors")))) (EApp (EVar "Some") (EVar "info")))))))))))))))
(DTypeSig true "fieldRead" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "fieldRead" ((PLit (LString "Some")) PWild) (ETuple (ELit (LInt 119)) (EListLit)))
(DFunDef false "fieldRead" (PWild (PVar "ordinal")) (ETuple (ELit (LInt 16)) (EListLit (EVar "ordinal"))))
(DTypeSig true "constructorFunction" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int")))))))
(DFunDef false "constructorFunction" ((PVar "state") (PVar "name") (PVar "constant") (PVar "arity")) (EApp (EApp (EApp (EApp (EVar "constructorWrapper") (EVar "state")) (EVar "name")) (EVar "arity")) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 11))) (EListLit (EApp (EVar "Immediate") (EVar "constant")) (EApp (EVar "Immediate") (EVar "arity")))))))
(DTypeSig true "consFunction" (TyFun (TyCon "EmitState") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))
(DFunDef false "consFunction" ((PVar "state")) (EApp (EApp (EApp (EApp (EVar "constructorWrapper") (EVar "state")) (ELit (LString "Cons"))) (ELit (LInt 2))) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 13))) (EListLit)))))
(DTypeSig false "constructorWrapper" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int")))))))
(DFunDef false "constructorWrapper" ((PVar "state") (PVar "name") (PVar "arity") (PVar "body")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (arm (PCon "Some" (PTuple (PVar "index") PWild)) () (EApp (EVar "Ok") (EMethodRef "index"))) (arm (PCon "None") () (ELet false (PVar "items") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "Emit") (ELit (LInt 1))) (EListLit (EApp (EVar "Immediate") (EVar "i")))))) (ERangeList (ELit (LInt 0)) (EVar "arity") false)) (EVar "body")) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 35))) (EListLit)))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EVar "items")) (EListLit)) (arm (PCon "Ok" (PVar "code")) () (EApp (EVar "Ok") (EVar "code"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EMethodRef "display") (EVar "fault"))))))) (ELam ((PVar "assembled")) (ELet false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (ELet false (PVar "code") (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EBinOp "++" (EBinOp "++" (ELit (LString "<constructor:")) (EApp (EVar "encodeComponent") (EVar "name"))) (ELit (LString ">")))) (EVar "arity")) (EVar "arity")) (ELit (LInt 0))) (EFieldAccess (EVar "assembled") "code")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.insert") (EMethodRef "index")) (EVar "code")) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (ELet false (PVar "refIndex") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "BytecodeFunction") (EMethodRef "index"))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ETuple (EVar "refIndex") (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))) (EApp (EVar "Ok") (EVar "refIndex"))))))))))))))
