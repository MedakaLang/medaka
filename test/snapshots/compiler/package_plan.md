# META
source_lines=279
stages=DESUGAR,MARK
# SOURCE
import backend.emit_plan.{EmitPlan, InstanceTable(..)}
import backend.emit_target.{Backend(..)}
import backend.global_plan.{initialisedModules, validateGlobalInit}
import backend.impl_groups.{ImplClauseGroup, validateImplGroups}
import backend.package_identity.{validateIdentityPlan, renderIdentityDefect}
import frontend.ast.{Route(..)}
import ir.core_ir.{
  CProgram(..), CBind(..), CClause(..), CExpr(..), DeclFacts,
  MethodEvidence(..), implOwner, entryKey, entryMethod, entryParts, originModule
}
import ir.core_walk.{foldExpr}
import types.symbol_origins.{SymbolOrigin(..)}
import support.ordmap.{omLookup, omHasKey, omFromNames, omKeys, omEmpty}
import list.{lookup, nub}
import map as M

-- Export kinds distinguish callable code from storage; neither is an absent export.
-- lint-disable-next-line rule-clone-type
public export data PackageBindingKind =
  | PackageFunction Int
  | PackageGlobal
  deriving (Eq, Debug)

public export data PackageBinding = PackageBinding {
  owner : String,
  name : String,
  coreName : String,
  kind : PackageBindingKind,
} deriving (Eq, Debug)

-- One dictionary instance: the module that owns its impl, its instance key,
-- its interface, and the field counts of its dictionary
-- `[hash | supers | slots | requires]`.
public export data PackageInstance = PackageInstance {
  owner : String,
  key : String,
  iface : String,
  supers : Int,
  requirements : Int,
  slots : Int,
} deriving (Eq, Debug)

-- Method pairs reference EmitPlan.implGroups; initializer names reference
-- EmitPlan.globalInit. Identity assignments remain owned by EmitPlan.identity.
public export data PackagePlan = PackagePlan {
  bindings : List PackageBinding,
  methods : List (String, String),
  initializers : List String,
  instances : List PackageInstance,
} deriving (Eq, Debug)

-- This inventories source declarations in the supplied Core graph, including
-- private bindings. Generated helper functions remain internal to the package.
-- The emission gateway must still validate the remaining plan, bodies and
-- physical symbols; declarations removed before lowering cannot be recovered.
export
planPackage : EmitPlan -> CProgram -> Result (List String) PackagePlan
planPackage emission program =
  let (CProgram binds _ _ impls _ facts) = program
  let defects =
    targetDefects emission
      ++ (match emission.identity
        Err faults => map renderIdentityDefect faults
        Ok identity =>
          map renderIdentityDefect (validateIdentityPlan program identity))
      ++ validateGlobalInit program emission.globalInit
      ++ validateImplGroups impls emission.implGroups
  if not (isEmpty defects) then
    Err defects
  else do
    bindings <- bindingRows facts binds M.Tip
    let methods =
      M.keys
        (M.fromList
          (map
            (group => (((group : ImplClauseGroup).method, group.key), ()))
            emission.implGroups))
    Ok PackagePlan {
      bindings = map snd (M.entries bindings),
      methods = methods,
      initializers =
        map (row => row.module) (initialisedModules emission.globalInit),
      instances = instanceRows emission facts,
    }

-- One row per instance of `EmitPlan.methodTables` whose impl has a recorded
-- owner, in key order. An instance with no owner (untyped Core) has no row.
instanceRows : EmitPlan -> DeclFacts -> List PackageInstance
instanceRows emission facts =
  flatMap
    ((key, table) => match implOwner facts key
      None => []
      Some owner => [
        PackageInstance {
          owner = owner,
          key = key,
          iface = (table : InstanceTable).iface,
          supers = optionOr 0 (lookup table.iface facts.factSupers),
          requirements = optionOr 0 (lookup key facts.factRequires),
          slots =
            length (optionOr [] (M.get table.iface emission.methodTables.slots)),
        },
      ])
    (M.entries emission.methodTables.instances)

targetDefects : EmitPlan -> List String
targetDefects emission = match emission.target
  LlvmBackend => match emission.wasmOnlyReach
    None => []
    Some _ =>
      ["package: a reach-filtered plan cannot describe the complete graph"]
  _ => ["package: native exports require an LLVM emit plan"]

bindingRows : DeclFacts ->
  List CBind ->
  M.Map (String, String) PackageBinding ->
  Result (List String) (M.Map (String, String) PackageBinding)
bindingRows _ [] rows = Ok rows
bindingRows facts ((CBind coreName clauses _ _) :: rest) rows =
  if coreName == "main" then
    bindingRows facts rest rows
  else do
    let origin = do
      origins <- facts.factSymbolOrigins
      omLookup coreName origins.functions
    kind <- bindingKind coreName clauses
    identity <- bindingIdentity coreName kind origin
    match identity
      None => bindingRows facts rest rows
      Some (owner, name) =>
        let key = (owner, name)
        if M.has key rows then
          Err ["package: duplicate export `\{owner}.\{name}`"]
        else
          bindingRows
            facts
            rest
            (M.set key (PackageBinding owner name coreName kind) rows)

bindingIdentity : String ->
  PackageBindingKind ->
  Option SymbolOrigin ->
  Result (List String) (Option (String, String))
bindingIdentity _ PackageGlobal (Some (ModuleOrigin _ "main")) = Ok None
bindingIdentity _ (PackageFunction _) (Some (GeneratedOrigin _ _)) = Ok None
bindingIdentity coreName _ (Some (ModuleOrigin owner name)) =
  if owner == "" || name == "" || coreName == "" then
    Err ["package: empty binding identity for `\{coreName}`"]
  else
    Ok (Some (owner, name))
bindingIdentity coreName _ _ =
  Err ["package: binding `\{coreName}` has no declaring module"]

bindingKind : String -> List CClause -> Result (List String) PackageBindingKind
bindingKind name [] = Err ["package: binding `\{name}` has no clauses"]
bindingKind _ [CClause [] _] = Ok PackageGlobal
bindingKind name ((CClause parameters _) :: rest) =
  let arity = length parameters
  if arity > 0
    && all
      (clause => match clause
        CClause other _ => length other == arity)
      rest then
    Ok (PackageFunction arity)
  else
    Err ["package: inconsistent physical arity for `\{name}`"]

-- The rows a native half exports for the library modules `libs`: its functions
-- and its global values.
export
exportRowsFor : List String -> PackagePlan -> List PackageBinding
exportRowsFor libs plan =
  let owners = omFromNames libs omEmpty
  filter ((row : PackageBinding) => omHasKey row.owner owners) plan.bindings

-- The instance rows a native half exports for the library modules `libs`.
export
instanceRowsFor : List String -> PackagePlan -> List PackageInstance
instanceRowsFor libs plan =
  let owners = omFromNames libs omEmpty
  filter ((row : PackageInstance) => omHasKey row.owner owners) plan.instances

-- The instance keys a bytecode half imports from the native half `libs`: the
-- instances a library module owns, each with a row. A library-owned impl with
-- no row has no native dictionary to link, so it is an error, not a copy.
export
importedInstanceKeys : List String ->
  PackagePlan ->
  CProgram ->
  Result String (List String)
importedInstanceKeys libs plan (CProgram _ _ _ impls _ facts) =
  let imported =
    map (row => (row : PackageInstance).key) (instanceRowsFor libs plan)
  let owners = omFromNames libs omEmpty
  let importedSet = omFromNames imported omEmpty
  let missing =
    filter
      (key => match implOwner facts key
        Some owner => omHasKey owner owners && not (omHasKey key importedSet)
        None => False)
      (omKeys (omFromNames (map entryKey impls) omEmpty))
  match missing
    [] => Ok imported
    key :: _ => Err "library instance \{key} has no native instance row"

-- The library items of the native half `libs` that name an impl key owned by
-- no library module (a user module, or no module at all): each hit is the item
-- (a bind's Core name, or `impl <key> <method>` for a method body of a
-- library-owned impl) and the user-owned key. The native half carries its own
-- copy of such an impl and runs it without the user module's globals, so the
-- split must refuse rather than run. Syntactic over the bodies in `libs`: an
-- unused library function that names one is a hit as well. Evidence routes
-- (`RKey`, at any depth of a `CMethod` or `CDict`) are the only Core nodes
-- that name an impl key.
export
libraryUserImplRefs : List String -> CProgram -> List (String, String)
libraryUserImplRefs libs (CProgram binds _ _ impls _ facts) =
  let userOwned =
    key => match implOwner facts key
      Some owner => not (elem owner libs)
      None => True
  let hits =
    item body =>
      map
        (key => (item, key))
        (nub (filter userOwned (foldExpr (acc e => acc ++ nodeKeys e) [] body)))
  flatMap
      ((CBind name clauses _ _) =>
        if elem (originModule facts name) libs then
          flatMap ((CClause _ body) => hits name body) clauses
        else
          [])
      binds
    ++ flatMap
      (entry => match implOwner facts (entryKey entry)
        Some owner =>
          if elem owner libs then
            hits
              "impl \{entryKey entry} \{entryMethod entry}"
              (snd (entryParts entry))
          else
            []
        None => [])
      impls

-- The impl keys the node itself names; foldExpr visits the children.
nodeKeys : CExpr -> List String
nodeKeys (CMethod _ ev) =
  flatMap routeKeys (ev.meDispatch :: ev.mePrereqs ++ ev.meContext)
nodeKeys (CDict _ routes) = flatMap routeKeys routes
nodeKeys _ = []

routeKeys : Route -> List String
routeKeys (RKey key reqs sups) = key :: flatMap routeKeys (reqs ++ sups)
routeKeys (RProj r _) = routeKeys r
routeKeys _ = []

export
validatePackagePlan : EmitPlan -> CProgram -> PackagePlan -> List String
validatePackagePlan emission program candidate =
  match planPackage emission program
    Err defects => defects
    Ok expected =>
      (if candidate.bindings == expected.bindings then
          []
        else
          ["package: binding exports disagree with Core"])
        ++ (if candidate.methods == expected.methods then
          []
        else
          ["package: method exports disagree with impl groups"])
        ++ (if candidate.initializers == expected.initializers then
          []
        else
          ["package: initializer order disagrees with the global plan"])
        ++ (if candidate.instances == expected.instances then
          []
        else
          ["package: instance exports disagree with method tables"])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "InstanceTable" true))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false) (mem "validateGlobalInit" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" false) (mem "validateImplGroups" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "validateIdentityPlan" false) (mem "renderIdentityDefect" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "implOwner" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "nub" false))))
(DUse false (UseAlias ("map") "M"))
(DData Public "PackageBindingKind" () ((variant "PackageFunction" (ConPos (TyCon "Int"))) (variant "PackageGlobal" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PackageBindingKind")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "PackageFunction" (PVar "__a0")) (PCon "PackageFunction" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "PackageGlobal") (PCon "PackageGlobal")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PackageBindingKind")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "PackageFunction" (PVar "__a0")) () (EBinOp "++" (ELit (LString "PackageFunction ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "PackageGlobal") () (ELit (LString "PackageGlobal")))))))
(DData Public "PackageBinding" () ((variant "PackageBinding" (ConNamed (field "owner" (TyCon "String")) (field "name" (TyCon "String")) (field "coreName" (TyCon "String")) (field "kind" (TyCon "PackageBindingKind"))))) ())
(DImpl true "Eq" ((TyCon "PackageBinding")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "PackageBinding" ((rf "owner" (PVar "__a0")) (rf "name" (PVar "__a1")) (rf "coreName" (PVar "__a2")) (rf "kind" (PVar "__a3"))) false) (PRec "PackageBinding" ((rf "owner" (PVar "__b0")) (rf "name" (PVar "__b1")) (rf "coreName" (PVar "__b2")) (rf "kind" (PVar "__b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2"))) (EApp (EApp (EVar "$core.eq") (EVar "__a3")) (EVar "__b3"))))))))
(DImpl true "Debug" ((TyCon "PackageBinding")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "PackageBinding" ((rf "owner" (PVar "__a0")) (rf "name" (PVar "__a1")) (rf "coreName" (PVar "__a2")) (rf "kind" (PVar "__a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageBinding {")) (ELit (LString " owner = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", name = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString ", coreName = "))) (EApp (EVar "$core.debug") (EVar "__a2"))) (ELit (LString ", kind = "))) (EApp (EVar "$core.debug") (EVar "__a3"))) (ELit (LString " }"))))))))
(DData Public "PackageInstance" () ((variant "PackageInstance" (ConNamed (field "owner" (TyCon "String")) (field "key" (TyCon "String")) (field "iface" (TyCon "String")) (field "supers" (TyCon "Int")) (field "requirements" (TyCon "Int")) (field "slots" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PackageInstance")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "PackageInstance" ((rf "owner" (PVar "__a0")) (rf "key" (PVar "__a1")) (rf "iface" (PVar "__a2")) (rf "supers" (PVar "__a3")) (rf "requirements" (PVar "__a4")) (rf "slots" (PVar "__a5"))) false) (PRec "PackageInstance" ((rf "owner" (PVar "__b0")) (rf "key" (PVar "__b1")) (rf "iface" (PVar "__b2")) (rf "supers" (PVar "__b3")) (rf "requirements" (PVar "__b4")) (rf "slots" (PVar "__b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2"))) (EApp (EApp (EVar "$core.eq") (EVar "__a3")) (EVar "__b3"))) (EApp (EApp (EVar "$core.eq") (EVar "__a4")) (EVar "__b4"))) (EApp (EApp (EVar "$core.eq") (EVar "__a5")) (EVar "__b5"))))))))
(DImpl true "Debug" ((TyCon "PackageInstance")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "PackageInstance" ((rf "owner" (PVar "__a0")) (rf "key" (PVar "__a1")) (rf "iface" (PVar "__a2")) (rf "supers" (PVar "__a3")) (rf "requirements" (PVar "__a4")) (rf "slots" (PVar "__a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageInstance {")) (ELit (LString " owner = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", key = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString ", iface = "))) (EApp (EVar "$core.debug") (EVar "__a2"))) (ELit (LString ", supers = "))) (EApp (EVar "$core.debug") (EVar "__a3"))) (ELit (LString ", requirements = "))) (EApp (EVar "$core.debug") (EVar "__a4"))) (ELit (LString ", slots = "))) (EApp (EVar "$core.debug") (EVar "__a5"))) (ELit (LString " }"))))))))
(DData Public "PackagePlan" () ((variant "PackagePlan" (ConNamed (field "bindings" (TyApp (TyCon "List") (TyCon "PackageBinding"))) (field "methods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "initializers" (TyApp (TyCon "List") (TyCon "String"))) (field "instances" (TyApp (TyCon "List") (TyCon "PackageInstance")))))) ())
(DImpl true "Eq" ((TyCon "PackagePlan")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "PackagePlan" ((rf "bindings" (PVar "__a0")) (rf "methods" (PVar "__a1")) (rf "initializers" (PVar "__a2")) (rf "instances" (PVar "__a3"))) false) (PRec "PackagePlan" ((rf "bindings" (PVar "__b0")) (rf "methods" (PVar "__b1")) (rf "initializers" (PVar "__b2")) (rf "instances" (PVar "__b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2"))) (EApp (EApp (EVar "$core.eq") (EVar "__a3")) (EVar "__b3"))))))))
(DImpl true "Debug" ((TyCon "PackagePlan")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "PackagePlan" ((rf "bindings" (PVar "__a0")) (rf "methods" (PVar "__a1")) (rf "initializers" (PVar "__a2")) (rf "instances" (PVar "__a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackagePlan {")) (ELit (LString " bindings = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", methods = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString ", initializers = "))) (EApp (EVar "$core.debug") (EVar "__a2"))) (ELit (LString ", instances = "))) (EApp (EVar "$core.debug") (EVar "__a3"))) (ELit (LString " }"))))))))
(DTypeSig true "planPackage" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PackagePlan")))))
(DFunDef false "planPackage" ((PVar "emission") (PVar "program")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "program")) (DoLet false false (PVar "defects") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "targetDefects") (EVar "emission")) (EMatch (EFieldAccess (EVar "emission") "identity") (arm (PCon "Err" (PVar "faults")) () (EApp (EApp (EVar "map") (EVar "renderIdentityDefect")) (EVar "faults"))) (arm (PCon "Ok" (PVar "identity")) () (EApp (EApp (EVar "map") (EVar "renderIdentityDefect")) (EApp (EApp (EVar "validateIdentityPlan") (EVar "program")) (EVar "identity")))))) (EApp (EApp (EVar "validateGlobalInit") (EVar "program")) (EFieldAccess (EVar "emission") "globalInit"))) (EApp (EApp (EVar "validateImplGroups") (EVar "impls")) (EFieldAccess (EVar "emission") "implGroups")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "defects"))) (EApp (EVar "Err") (EVar "defects")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "binds")) (EVar "M.Tip"))) (ELam ((PVar "bindings")) (ELet false (PVar "methods") (EApp (EVar "M.keys") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "group")) (ETuple (ETuple (EFieldAccess (EAnnot (EVar "group") (TyCon "ImplClauseGroup")) "method") (EFieldAccess (EVar "group") "key")) (ELit LUnit)))) (EFieldAccess (EVar "emission") "implGroups")))) (EApp (EVar "Ok") (ERecordCreate "PackagePlan" ((fa "bindings" (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "M.entries") (EVar "bindings")))) (fa "methods" (EVar "methods")) (fa "initializers" (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "emission") "globalInit")))) (fa "instances" (EApp (EApp (EVar "instanceRows") (EVar "emission")) (EVar "facts")))))))))))))
(DTypeSig false "instanceRows" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "DeclFacts") (TyApp (TyCon "List") (TyCon "PackageInstance")))))
(DFunDef false "instanceRows" ((PVar "emission") (PVar "facts")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") (PVar "table"))) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "owner")) () (EListLit (ERecordCreate "PackageInstance" ((fa "owner" (EVar "owner")) (fa "key" (EVar "key")) (fa "iface" (EFieldAccess (EAnnot (EVar "table") (TyCon "InstanceTable")) "iface")) (fa "supers" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "table") "iface")) (EFieldAccess (EVar "facts") "factSupers")))) (fa "requirements" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookup") (EVar "key")) (EFieldAccess (EVar "facts") "factRequires")))) (fa "slots" (EApp (EVar "length") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "table") "iface")) (EFieldAccess (EFieldAccess (EVar "emission") "methodTables") "slots")))))))))))) (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "emission") "methodTables") "instances"))))
(DTypeSig false "targetDefects" (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "targetDefects" ((PVar "emission")) (EMatch (EFieldAccess (EVar "emission") "target") (arm (PCon "LlvmBackend") () (EMatch (EFieldAccess (EVar "emission") "wasmOnlyReach") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "package: a reach-filtered plan cannot describe the complete graph")))))) (arm PWild () (EListLit (ELit (LString "package: native exports require an LLVM emit plan"))))))
(DTypeSig false "bindingRows" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBinding")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBinding")))))))
(DFunDef false "bindingRows" (PWild (PList) (PVar "rows")) (EApp (EVar "Ok") (EVar "rows")))
(DFunDef false "bindingRows" ((PVar "facts") (PCons (PCon "CBind" (PVar "coreName") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "rows")) (EIf (EBinOp "==" (EVar "coreName") (ELit (LString "main"))) (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EVar "rows")) (ELet false (PVar "origin") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "omLookup") (EVar "coreName")) (EFieldAccess (EVar "origins") "functions")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bindingKind") (EVar "coreName")) (EVar "clauses"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindingIdentity") (EVar "coreName")) (EVar "kind")) (EVar "origin"))) (ELam ((PVar "identity")) (EMatch (EVar "identity") (arm (PCon "None") () (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EVar "rows"))) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "name"))) () (EBlock (DoLet false false (PVar "key") (ETuple (EVar "owner") (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "rows")) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "package: duplicate export `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "PackageBinding") (EVar "owner")) (EVar "name")) (EVar "coreName")) (EVar "kind"))) (EVar "rows")))))))))))))))
(DTypeSig false "bindingIdentity" (TyFun (TyCon "String") (TyFun (TyCon "PackageBindingKind") (TyFun (TyApp (TyCon "Option") (TyCon "SymbolOrigin")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "bindingIdentity" (PWild (PCon "PackageGlobal") (PCon "Some" (PCon "ModuleOrigin" PWild (PLit (LString "main"))))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "bindingIdentity" (PWild (PCon "PackageFunction" PWild) (PCon "Some" (PCon "GeneratedOrigin" PWild PWild))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "bindingIdentity" ((PVar "coreName") PWild (PCon "Some" (PCon "ModuleOrigin" (PVar "owner") (PVar "name")))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "owner") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString "")))) (EBinOp "==" (EVar "coreName") (ELit (LString "")))) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: empty binding identity for `")) (EApp (EVar "$core.display") (EVar "coreName"))) (ELit (LString "`"))))) (EApp (EVar "Ok") (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name"))))))
(DFunDef false "bindingIdentity" ((PVar "coreName") PWild PWild) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: binding `")) (EApp (EVar "$core.display") (EVar "coreName"))) (ELit (LString "` has no declaring module"))))))
(DTypeSig false "bindingKind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PackageBindingKind")))))
(DFunDef false "bindingKind" ((PVar "name") (PList)) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: binding `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has no clauses"))))))
(DFunDef false "bindingKind" (PWild (PList (PCon "CClause" (PList) PWild))) (EApp (EVar "Ok") (EVar "PackageGlobal")))
(DFunDef false "bindingKind" ((PVar "name") (PCons (PCon "CClause" (PVar "parameters") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "length") (EVar "parameters"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "all") (ELam ((PVar "clause")) (EMatch (EVar "clause") (arm (PCon "CClause" (PVar "other") PWild) () (EBinOp "==" (EApp (EVar "length") (EVar "other")) (EVar "arity")))))) (EVar "rest"))) (EApp (EVar "Ok") (EApp (EVar "PackageFunction") (EVar "arity"))) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: inconsistent physical arity for `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))))))
(DTypeSig true "exportRowsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "PackageBinding")))))
(DFunDef false "exportRowsFor" ((PVar "libs") (PVar "plan")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageBinding")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "owner")) (EVar "owners"))))) (EFieldAccess (EVar "plan") "bindings")))))
(DTypeSig true "instanceRowsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "PackageInstance")))))
(DFunDef false "instanceRowsFor" ((PVar "libs") (PVar "plan")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "owner")) (EVar "owners"))))) (EFieldAccess (EVar "plan") "instances")))))
(DTypeSig true "importedInstanceKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedInstanceKeys" ((PVar "libs") (PVar "plan") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EAnnot (EVar "row") (TyCon "PackageInstance")) "key"))) (EApp (EApp (EVar "instanceRowsFor") (EVar "libs")) (EVar "plan")))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoLet false false (PVar "importedSet") (EApp (EApp (EVar "omFromNames") (EVar "imported")) (EVar "omEmpty"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "owners")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "importedSet"))))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EApp (EVar "Ok") (EVar "imported"))) (arm (PCons (PVar "key") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "library instance ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " has no native instance row")))))))))
(DTypeSig true "libraryUserImplRefs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "libraryUserImplRefs" ((PVar "libs") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "userOwned") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "owner")) (EVar "libs")))) (arm (PCon "None") () (EVar "True"))))) (DoLet false false (PVar "hits") (ELam ((PVar "item") (PVar "body")) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EVar "item") (EVar "key")))) (EApp (EVar "nub") (EApp (EApp (EVar "filter") (EVar "userOwned")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "++" (EVar "acc") (EApp (EVar "nodeKeys") (EVar "e"))))) (EListLit)) (EVar "body"))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EIf (EApp (EApp (EVar "elem") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (EVar "libs")) (EApp (EApp (EVar "flatMap") (ELam ((PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EVar "hits") (EVar "name")) (EVar "body")))) (EVar "clauses")) (EListLit)))) (EVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "entry"))) (arm (PCon "Some" (PVar "owner")) () (EIf (EApp (EApp (EVar "elem") (EVar "owner")) (EVar "libs")) (EApp (EApp (EVar "hits") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString "")))) (EApp (EVar "snd") (EApp (EVar "entryParts") (EVar "entry")))) (EListLit))) (arm (PCon "None") () (EListLit))))) (EVar "impls"))))))
(DTypeSig false "nodeKeys" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nodeKeys" ((PCon "CMethod" PWild (PVar "ev"))) (EApp (EApp (EVar "flatMap") (EVar "routeKeys")) (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))))
(DFunDef false "nodeKeys" ((PCon "CDict" PWild (PVar "routes"))) (EApp (EApp (EVar "flatMap") (EVar "routeKeys")) (EVar "routes")))
(DFunDef false "nodeKeys" (PWild) (EListLit))
(DTypeSig false "routeKeys" (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "routeKeys" ((PCon "RKey" (PVar "key") (PVar "reqs") (PVar "sups"))) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "flatMap") (EVar "routeKeys")) (EBinOp "++" (EVar "reqs") (EVar "sups")))))
(DFunDef false "routeKeys" ((PCon "RProj" (PVar "r") PWild)) (EApp (EVar "routeKeys") (EVar "r")))
(DFunDef false "routeKeys" (PWild) (EListLit))
(DTypeSig true "validatePackagePlan" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "validatePackagePlan" ((PVar "emission") (PVar "program") (PVar "candidate")) (EMatch (EApp (EApp (EVar "planPackage") (EVar "emission")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EVar "defects")) (arm (PCon "Ok" (PVar "expected")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "bindings") (EFieldAccess (EVar "expected") "bindings")) (EListLit) (EListLit (ELit (LString "package: binding exports disagree with Core")))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "methods") (EFieldAccess (EVar "expected") "methods")) (EListLit) (EListLit (ELit (LString "package: method exports disagree with impl groups"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "initializers") (EFieldAccess (EVar "expected") "initializers")) (EListLit) (EListLit (ELit (LString "package: initializer order disagrees with the global plan"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "instances") (EFieldAccess (EVar "expected") "instances")) (EListLit) (EListLit (ELit (LString "package: instance exports disagree with method tables"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "InstanceTable" true))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false) (mem "validateGlobalInit" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" false) (mem "validateImplGroups" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "validateIdentityPlan" false) (mem "renderIdentityDefect" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "implOwner" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "nub" false))))
(DUse false (UseAlias ("map") "M"))
(DData Public "PackageBindingKind" () ((variant "PackageFunction" (ConPos (TyCon "Int"))) (variant "PackageGlobal" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PackageBindingKind")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "PackageFunction" (PVar "__a0")) (PCon "PackageFunction" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "PackageGlobal") (PCon "PackageGlobal")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PackageBindingKind")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "PackageFunction" (PVar "__a0")) () (EBinOp "++" (ELit (LString "PackageFunction ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "PackageGlobal") () (ELit (LString "PackageGlobal")))))))
(DData Public "PackageBinding" () ((variant "PackageBinding" (ConNamed (field "owner" (TyCon "String")) (field "name" (TyCon "String")) (field "coreName" (TyCon "String")) (field "kind" (TyCon "PackageBindingKind"))))) ())
(DImpl true "Eq" ((TyCon "PackageBinding")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "PackageBinding" ((rf "owner" (PVar "__a0")) (rf "name" (PVar "__a1")) (rf "coreName" (PVar "__a2")) (rf "kind" (PVar "__a3"))) false) (PRec "PackageBinding" ((rf "owner" (PVar "__b0")) (rf "name" (PVar "__b1")) (rf "coreName" (PVar "__b2")) (rf "kind" (PVar "__b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2"))) (EApp (EApp (EVar "$core.eq") (EVar "__a3")) (EVar "__b3"))))))))
(DImpl true "Debug" ((TyCon "PackageBinding")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "PackageBinding" ((rf "owner" (PVar "__a0")) (rf "name" (PVar "__a1")) (rf "coreName" (PVar "__a2")) (rf "kind" (PVar "__a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageBinding {")) (ELit (LString " owner = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", name = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString ", coreName = "))) (EApp (EVar "$core.debug") (EVar "__a2"))) (ELit (LString ", kind = "))) (EApp (EVar "$core.debug") (EVar "__a3"))) (ELit (LString " }"))))))))
(DData Public "PackageInstance" () ((variant "PackageInstance" (ConNamed (field "owner" (TyCon "String")) (field "key" (TyCon "String")) (field "iface" (TyCon "String")) (field "supers" (TyCon "Int")) (field "requirements" (TyCon "Int")) (field "slots" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PackageInstance")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "PackageInstance" ((rf "owner" (PVar "__a0")) (rf "key" (PVar "__a1")) (rf "iface" (PVar "__a2")) (rf "supers" (PVar "__a3")) (rf "requirements" (PVar "__a4")) (rf "slots" (PVar "__a5"))) false) (PRec "PackageInstance" ((rf "owner" (PVar "__b0")) (rf "key" (PVar "__b1")) (rf "iface" (PVar "__b2")) (rf "supers" (PVar "__b3")) (rf "requirements" (PVar "__b4")) (rf "slots" (PVar "__b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2"))) (EApp (EApp (EVar "$core.eq") (EVar "__a3")) (EVar "__b3"))) (EApp (EApp (EVar "$core.eq") (EVar "__a4")) (EVar "__b4"))) (EApp (EApp (EVar "$core.eq") (EVar "__a5")) (EVar "__b5"))))))))
(DImpl true "Debug" ((TyCon "PackageInstance")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "PackageInstance" ((rf "owner" (PVar "__a0")) (rf "key" (PVar "__a1")) (rf "iface" (PVar "__a2")) (rf "supers" (PVar "__a3")) (rf "requirements" (PVar "__a4")) (rf "slots" (PVar "__a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageInstance {")) (ELit (LString " owner = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", key = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString ", iface = "))) (EApp (EVar "$core.debug") (EVar "__a2"))) (ELit (LString ", supers = "))) (EApp (EVar "$core.debug") (EVar "__a3"))) (ELit (LString ", requirements = "))) (EApp (EVar "$core.debug") (EVar "__a4"))) (ELit (LString ", slots = "))) (EApp (EVar "$core.debug") (EVar "__a5"))) (ELit (LString " }"))))))))
(DData Public "PackagePlan" () ((variant "PackagePlan" (ConNamed (field "bindings" (TyApp (TyCon "List") (TyCon "PackageBinding"))) (field "methods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "initializers" (TyApp (TyCon "List") (TyCon "String"))) (field "instances" (TyApp (TyCon "List") (TyCon "PackageInstance")))))) ())
(DImpl true "Eq" ((TyCon "PackagePlan")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "PackagePlan" ((rf "bindings" (PVar "__a0")) (rf "methods" (PVar "__a1")) (rf "initializers" (PVar "__a2")) (rf "instances" (PVar "__a3"))) false) (PRec "PackagePlan" ((rf "bindings" (PVar "__b0")) (rf "methods" (PVar "__b1")) (rf "initializers" (PVar "__b2")) (rf "instances" (PVar "__b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2"))) (EApp (EApp (EVar "$core.eq") (EVar "__a3")) (EVar "__b3"))))))))
(DImpl true "Debug" ((TyCon "PackagePlan")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "PackagePlan" ((rf "bindings" (PVar "__a0")) (rf "methods" (PVar "__a1")) (rf "initializers" (PVar "__a2")) (rf "instances" (PVar "__a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackagePlan {")) (ELit (LString " bindings = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", methods = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString ", initializers = "))) (EApp (EVar "$core.debug") (EVar "__a2"))) (ELit (LString ", instances = "))) (EApp (EVar "$core.debug") (EVar "__a3"))) (ELit (LString " }"))))))))
(DTypeSig true "planPackage" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PackagePlan")))))
(DFunDef false "planPackage" ((PVar "emission") (PVar "program")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "program")) (DoLet false false (PVar "defects") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "targetDefects") (EVar "emission")) (EMatch (EFieldAccess (EVar "emission") "identity") (arm (PCon "Err" (PVar "faults")) () (EApp (EApp (EMethodRef "map") (EVar "renderIdentityDefect")) (EVar "faults"))) (arm (PCon "Ok" (PVar "identity")) () (EApp (EApp (EMethodRef "map") (EVar "renderIdentityDefect")) (EApp (EApp (EVar "validateIdentityPlan") (EVar "program")) (EVar "identity")))))) (EApp (EApp (EVar "validateGlobalInit") (EVar "program")) (EFieldAccess (EVar "emission") "globalInit"))) (EApp (EApp (EVar "validateImplGroups") (EVar "impls")) (EFieldAccess (EVar "emission") "implGroups")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "defects"))) (EApp (EVar "Err") (EVar "defects")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "binds")) (EVar "M.Tip"))) (ELam ((PVar "bindings")) (ELet false (PVar "methods") (EApp (EVar "M.keys") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "group")) (ETuple (ETuple (EFieldAccess (EAnnot (EVar "group") (TyCon "ImplClauseGroup")) "method") (EFieldAccess (EVar "group") "key")) (ELit LUnit)))) (EFieldAccess (EVar "emission") "implGroups")))) (EApp (EVar "Ok") (ERecordCreate "PackagePlan" ((fa "bindings" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "M.entries") (EVar "bindings")))) (fa "methods" (EVar "methods")) (fa "initializers" (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "emission") "globalInit")))) (fa "instances" (EApp (EApp (EVar "instanceRows") (EVar "emission")) (EVar "facts")))))))))))))
(DTypeSig false "instanceRows" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "DeclFacts") (TyApp (TyCon "List") (TyCon "PackageInstance")))))
(DFunDef false "instanceRows" ((PVar "emission") (PVar "facts")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") (PVar "table"))) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "owner")) () (EListLit (ERecordCreate "PackageInstance" ((fa "owner" (EVar "owner")) (fa "key" (EVar "key")) (fa "iface" (EFieldAccess (EAnnot (EVar "table") (TyCon "InstanceTable")) "iface")) (fa "supers" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "table") "iface")) (EFieldAccess (EVar "facts") "factSupers")))) (fa "requirements" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookup") (EVar "key")) (EFieldAccess (EVar "facts") "factRequires")))) (fa "slots" (EApp (EMethodRef "length") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "table") "iface")) (EFieldAccess (EFieldAccess (EVar "emission") "methodTables") "slots")))))))))))) (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "emission") "methodTables") "instances"))))
(DTypeSig false "targetDefects" (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "targetDefects" ((PVar "emission")) (EMatch (EFieldAccess (EVar "emission") "target") (arm (PCon "LlvmBackend") () (EMatch (EFieldAccess (EVar "emission") "wasmOnlyReach") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "package: a reach-filtered plan cannot describe the complete graph")))))) (arm PWild () (EListLit (ELit (LString "package: native exports require an LLVM emit plan"))))))
(DTypeSig false "bindingRows" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBinding")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBinding")))))))
(DFunDef false "bindingRows" (PWild (PList) (PVar "rows")) (EApp (EVar "Ok") (EVar "rows")))
(DFunDef false "bindingRows" ((PVar "facts") (PCons (PCon "CBind" (PVar "coreName") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "rows")) (EIf (EBinOp "==" (EVar "coreName") (ELit (LString "main"))) (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EVar "rows")) (ELet false (PVar "origin") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "omLookup") (EVar "coreName")) (EFieldAccess (EVar "origins") "functions")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bindingKind") (EVar "coreName")) (EVar "clauses"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindingIdentity") (EVar "coreName")) (EVar "kind")) (EVar "origin"))) (ELam ((PVar "identity")) (EMatch (EVar "identity") (arm (PCon "None") () (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EVar "rows"))) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "name"))) () (EBlock (DoLet false false (PVar "key") (ETuple (EVar "owner") (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "rows")) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "package: duplicate export `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "PackageBinding") (EVar "owner")) (EVar "name")) (EVar "coreName")) (EVar "kind"))) (EVar "rows")))))))))))))))
(DTypeSig false "bindingIdentity" (TyFun (TyCon "String") (TyFun (TyCon "PackageBindingKind") (TyFun (TyApp (TyCon "Option") (TyCon "SymbolOrigin")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "bindingIdentity" (PWild (PCon "PackageGlobal") (PCon "Some" (PCon "ModuleOrigin" PWild (PLit (LString "main"))))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "bindingIdentity" (PWild (PCon "PackageFunction" PWild) (PCon "Some" (PCon "GeneratedOrigin" PWild PWild))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "bindingIdentity" ((PVar "coreName") PWild (PCon "Some" (PCon "ModuleOrigin" (PVar "owner") (PVar "name")))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "owner") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString "")))) (EBinOp "==" (EVar "coreName") (ELit (LString "")))) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: empty binding identity for `")) (EApp (EVar "$core.display") (EVar "coreName"))) (ELit (LString "`"))))) (EApp (EVar "Ok") (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name"))))))
(DFunDef false "bindingIdentity" ((PVar "coreName") PWild PWild) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: binding `")) (EApp (EVar "$core.display") (EVar "coreName"))) (ELit (LString "` has no declaring module"))))))
(DTypeSig false "bindingKind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PackageBindingKind")))))
(DFunDef false "bindingKind" ((PVar "name") (PList)) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: binding `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has no clauses"))))))
(DFunDef false "bindingKind" (PWild (PList (PCon "CClause" (PList) PWild))) (EApp (EVar "Ok") (EVar "PackageGlobal")))
(DFunDef false "bindingKind" ((PVar "name") (PCons (PCon "CClause" (PVar "parameters") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "arity") (EApp (EMethodRef "length") (EVar "parameters"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (ELam ((PVar "clause")) (EMatch (EVar "clause") (arm (PCon "CClause" (PVar "other") PWild) () (EBinOp "==" (EApp (EMethodRef "length") (EVar "other")) (EVar "arity")))))) (EVar "rest"))) (EApp (EVar "Ok") (EApp (EVar "PackageFunction") (EVar "arity"))) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: inconsistent physical arity for `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))))))
(DTypeSig true "exportRowsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "PackageBinding")))))
(DFunDef false "exportRowsFor" ((PVar "libs") (PVar "plan")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageBinding")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "owner")) (EVar "owners"))))) (EFieldAccess (EVar "plan") "bindings")))))
(DTypeSig true "instanceRowsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "PackageInstance")))))
(DFunDef false "instanceRowsFor" ((PVar "libs") (PVar "plan")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "owner")) (EVar "owners"))))) (EFieldAccess (EVar "plan") "instances")))))
(DTypeSig true "importedInstanceKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedInstanceKeys" ((PVar "libs") (PVar "plan") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EAnnot (EVar "row") (TyCon "PackageInstance")) "key"))) (EApp (EApp (EVar "instanceRowsFor") (EVar "libs")) (EVar "plan")))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoLet false false (PVar "importedSet") (EApp (EApp (EVar "omFromNames") (EVar "imported")) (EVar "omEmpty"))) (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "owners")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "importedSet"))))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EApp (EVar "Ok") (EVar "imported"))) (arm (PCons (PVar "key") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "library instance ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " has no native instance row")))))))))
(DTypeSig true "libraryUserImplRefs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "libraryUserImplRefs" ((PVar "libs") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "userOwned") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "owner")) (EVar "libs")))) (arm (PCon "None") () (EVar "True"))))) (DoLet false false (PVar "hits") (ELam ((PVar "item") (PVar "body")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EVar "item") (EVar "key")))) (EApp (EVar "nub") (EApp (EApp (EMethodRef "filter") (EVar "userOwned")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "++" (EVar "acc") (EApp (EVar "nodeKeys") (EVar "e"))))) (EListLit)) (EVar "body"))))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EIf (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (EVar "libs")) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EVar "hits") (EVar "name")) (EVar "body")))) (EVar "clauses")) (EListLit)))) (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "entry"))) (arm (PCon "Some" (PVar "owner")) () (EIf (EApp (EApp (EDictApp "elem") (EVar "owner")) (EVar "libs")) (EApp (EApp (EVar "hits") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString "")))) (EApp (EVar "snd") (EApp (EVar "entryParts") (EVar "entry")))) (EListLit))) (arm (PCon "None") () (EListLit))))) (EVar "impls"))))))
(DTypeSig false "nodeKeys" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nodeKeys" ((PCon "CMethod" PWild (PVar "ev"))) (EApp (EApp (EDictApp "flatMap") (EVar "routeKeys")) (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))))
(DFunDef false "nodeKeys" ((PCon "CDict" PWild (PVar "routes"))) (EApp (EApp (EDictApp "flatMap") (EVar "routeKeys")) (EVar "routes")))
(DFunDef false "nodeKeys" (PWild) (EListLit))
(DTypeSig false "routeKeys" (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "routeKeys" ((PCon "RKey" (PVar "key") (PVar "reqs") (PVar "sups"))) (EBinOp "::" (EVar "key") (EApp (EApp (EDictApp "flatMap") (EVar "routeKeys")) (EBinOp "++" (EVar "reqs") (EVar "sups")))))
(DFunDef false "routeKeys" ((PCon "RProj" (PVar "r") PWild)) (EApp (EVar "routeKeys") (EVar "r")))
(DFunDef false "routeKeys" (PWild) (EListLit))
(DTypeSig true "validatePackagePlan" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "validatePackagePlan" ((PVar "emission") (PVar "program") (PVar "candidate")) (EMatch (EApp (EApp (EVar "planPackage") (EVar "emission")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EVar "defects")) (arm (PCon "Ok" (PVar "expected")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "bindings") (EFieldAccess (EVar "expected") "bindings")) (EListLit) (EListLit (ELit (LString "package: binding exports disagree with Core")))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "methods") (EFieldAccess (EVar "expected") "methods")) (EListLit) (EListLit (ELit (LString "package: method exports disagree with impl groups"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "initializers") (EFieldAccess (EVar "expected") "initializers")) (EListLit) (EListLit (ELit (LString "package: initializer order disagrees with the global plan"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "instances") (EFieldAccess (EVar "expected") "instances")) (EListLit) (EListLit (ELit (LString "package: instance exports disagree with method tables"))))))))
