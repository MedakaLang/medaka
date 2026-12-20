# META
source_lines=267
stages=DESUGAR,MARK
# SOURCE
import backend.emit_plan.{EmitPlan, InstanceTable(..)}
import backend.emit_target.{Backend(..)}
import backend.global_plan.{initialisedModules, validateGlobalInit}
import backend.impl_groups.{validateImplGroups}
import backend.package_identity.{validateIdentityPlan, renderIdentityDefect}
import ir.core_ir.{
  CProgram(..), CBind(..), CClause(..), CImplEntry, DeclFacts, implOwner,
  entryKey, entryMethod, entryValueArity, leadingDictParams
}
import types.symbol_origins.{SymbolOrigin(..)}
import support.ordmap.{omLookup, omHasKey, omFromNames, omKeys, omEmpty}
import list.{lookup}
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
  dicts : Int,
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

-- One impl group the package defines: its method, its instance key, and the
-- value parameters its entries take after their leading dictionaries.
public export data PackageMethod = PackageMethod {
  pmMethod : String,
  pmKey : String,
  pmArity : Int,
} deriving (Eq, Debug)

-- Method rows reference EmitPlan.implGroups; initializer names reference
-- EmitPlan.globalInit. Identity assignments remain owned by EmitPlan.identity.
public export data PackagePlan = PackagePlan {
  bindings : List PackageBinding,
  methods : List PackageMethod,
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
    bindings <- bindingRows facts binds M.empty
    Ok PackagePlan {
      bindings = map snd (M.entries bindings),
      methods = methodRows impls,
      initializers =
        map (row => row.module) (initialisedModules emission.globalInit),
      instances = instanceRows emission facts,
    }

-- One row per impl group (the entries of one method and instance key, which
-- `validateImplGroups` holds the plan's groups to), in (method, key) order,
-- with the value arity of the group's first entry (`entryValueArity`, the arity
-- the call stamp reads; `core_validate.validateCalls` holds every entry of a
-- group to it).
export
methodRows : List CImplEntry -> List PackageMethod
methodRows impls =
  M.values
    (fold
      (rows entry =>
        let at = (entryMethod entry, entryKey entry)
        if M.has at rows then
          rows
        else
          M.insert
            at
            PackageMethod {
              pmMethod = entryMethod entry,
              pmKey = entryKey entry,
              pmArity = entryValueArity entry,
            }
            rows)
      M.empty
      impls)

-- One row per instance of `EmitPlan.methodTables` whose impl has a recorded
-- owner, in key order. An instance with no owner (untyped Core) has no row.
export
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
            (M.insert
              key
              (PackageBinding owner name coreName kind (bindingDicts clauses))
              rows)

-- The leading `$dict` parameters of a binding's first clause: the dictionaries
-- a caller supplies before the value arguments. A value has none.
bindingDicts : List CClause -> Int
bindingDicts ((CClause parameters _) :: _) = leadingDictParams parameters
bindingDicts [] = 0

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

-- What a binding's clauses make of it as an export: a value, or a function of
-- the one arity all its clauses take.
export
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
(DUse false (UseGroup ("backend" "impl_groups") ((mem "validateImplGroups" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "validateIdentityPlan" false) (mem "renderIdentityDefect" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" false) (mem "DeclFacts" false) (mem "implOwner" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryValueArity" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseAlias ("map") "M"))
(DData Public "PackageBindingKind" () ((variant "PackageFunction" (ConPos (TyCon "Int"))) (variant "PackageGlobal" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PackageBindingKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PackageFunction" (PVar "$der$a0")) (PCon "PackageFunction" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "PackageGlobal") (PCon "PackageGlobal")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PackageBindingKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PackageFunction" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "PackageFunction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "PackageGlobal") () (ELit (LString "PackageGlobal")))))))
(DData Public "PackageBinding" () ((variant "PackageBinding" (ConNamed (field "owner" (TyCon "String")) (field "name" (TyCon "String")) (field "coreName" (TyCon "String")) (field "kind" (TyCon "PackageBindingKind")) (field "dicts" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PackageBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PackageBinding" ((rf "owner" (PVar "$der$a0")) (rf "name" (PVar "$der$a1")) (rf "coreName" (PVar "$der$a2")) (rf "kind" (PVar "$der$a3")) (rf "dicts" (PVar "$der$a4"))) false) (PRec "PackageBinding" ((rf "owner" (PVar "$der$b0")) (rf "name" (PVar "$der$b1")) (rf "coreName" (PVar "$der$b2")) (rf "kind" (PVar "$der$b3")) (rf "dicts" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "PackageBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PackageBinding" ((rf "owner" (PVar "$der$a0")) (rf "name" (PVar "$der$a1")) (rf "coreName" (PVar "$der$a2")) (rf "kind" (PVar "$der$a3")) (rf "dicts" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageBinding {")) (ELit (LString " owner = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", name = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", coreName = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", dicts = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "PackageInstance" () ((variant "PackageInstance" (ConNamed (field "owner" (TyCon "String")) (field "key" (TyCon "String")) (field "iface" (TyCon "String")) (field "supers" (TyCon "Int")) (field "requirements" (TyCon "Int")) (field "slots" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PackageInstance")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PackageInstance" ((rf "owner" (PVar "$der$a0")) (rf "key" (PVar "$der$a1")) (rf "iface" (PVar "$der$a2")) (rf "supers" (PVar "$der$a3")) (rf "requirements" (PVar "$der$a4")) (rf "slots" (PVar "$der$a5"))) false) (PRec "PackageInstance" ((rf "owner" (PVar "$der$b0")) (rf "key" (PVar "$der$b1")) (rf "iface" (PVar "$der$b2")) (rf "supers" (PVar "$der$b3")) (rf "requirements" (PVar "$der$b4")) (rf "slots" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "PackageInstance")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PackageInstance" ((rf "owner" (PVar "$der$a0")) (rf "key" (PVar "$der$a1")) (rf "iface" (PVar "$der$a2")) (rf "supers" (PVar "$der$a3")) (rf "requirements" (PVar "$der$a4")) (rf "slots" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageInstance {")) (ELit (LString " owner = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", key = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", iface = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", supers = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", requirements = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", slots = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "PackageMethod" () ((variant "PackageMethod" (ConNamed (field "pmMethod" (TyCon "String")) (field "pmKey" (TyCon "String")) (field "pmArity" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PackageMethod")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PackageMethod" ((rf "pmMethod" (PVar "$der$a0")) (rf "pmKey" (PVar "$der$a1")) (rf "pmArity" (PVar "$der$a2"))) false) (PRec "PackageMethod" ((rf "pmMethod" (PVar "$der$b0")) (rf "pmKey" (PVar "$der$b1")) (rf "pmArity" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "PackageMethod")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PackageMethod" ((rf "pmMethod" (PVar "$der$a0")) (rf "pmKey" (PVar "$der$a1")) (rf "pmArity" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageMethod {")) (ELit (LString " pmMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", pmKey = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", pmArity = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "PackagePlan" () ((variant "PackagePlan" (ConNamed (field "bindings" (TyApp (TyCon "List") (TyCon "PackageBinding"))) (field "methods" (TyApp (TyCon "List") (TyCon "PackageMethod"))) (field "initializers" (TyApp (TyCon "List") (TyCon "String"))) (field "instances" (TyApp (TyCon "List") (TyCon "PackageInstance")))))) ())
(DImpl true "Eq" ((TyCon "PackagePlan")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PackagePlan" ((rf "bindings" (PVar "$der$a0")) (rf "methods" (PVar "$der$a1")) (rf "initializers" (PVar "$der$a2")) (rf "instances" (PVar "$der$a3"))) false) (PRec "PackagePlan" ((rf "bindings" (PVar "$der$b0")) (rf "methods" (PVar "$der$b1")) (rf "initializers" (PVar "$der$b2")) (rf "instances" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "PackagePlan")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PackagePlan" ((rf "bindings" (PVar "$der$a0")) (rf "methods" (PVar "$der$a1")) (rf "initializers" (PVar "$der$a2")) (rf "instances" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackagePlan {")) (ELit (LString " bindings = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", methods = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", initializers = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", instances = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "planPackage" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PackagePlan")))))
(DFunDef false "planPackage" ((PVar "emission") (PVar "program")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "program")) (DoLet false false (PVar "defects") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "targetDefects") (EVar "emission")) (EMatch (EFieldAccess (EVar "emission") "identity") (arm (PCon "Err" (PVar "faults")) () (EApp (EApp (EVar "map") (EVar "renderIdentityDefect")) (EVar "faults"))) (arm (PCon "Ok" (PVar "identity")) () (EApp (EApp (EVar "map") (EVar "renderIdentityDefect")) (EApp (EApp (EVar "validateIdentityPlan") (EVar "program")) (EVar "identity")))))) (EApp (EApp (EVar "validateGlobalInit") (EVar "program")) (EFieldAccess (EVar "emission") "globalInit"))) (EApp (EApp (EVar "validateImplGroups") (EVar "impls")) (EFieldAccess (EVar "emission") "implGroups")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "defects"))) (EApp (EVar "Err") (EVar "defects")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "binds")) (EVar "M.empty"))) (ELam ((PVar "bindings")) (EApp (EVar "Ok") (ERecordCreate "PackagePlan" ((fa "bindings" (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "M.entries") (EVar "bindings")))) (fa "methods" (EApp (EVar "methodRows") (EVar "impls"))) (fa "initializers" (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "emission") "globalInit")))) (fa "instances" (EApp (EApp (EVar "instanceRows") (EVar "emission")) (EVar "facts"))))))))))))
(DTypeSig true "methodRows" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "PackageMethod"))))
(DFunDef false "methodRows" ((PVar "impls")) (EApp (EVar "M.values") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "rows") (PVar "entry")) (EBlock (DoLet false false (PVar "at") (ETuple (EApp (EVar "entryMethod") (EVar "entry")) (EApp (EVar "entryKey") (EVar "entry")))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "at")) (EVar "rows")) (EVar "rows") (EApp (EApp (EApp (EVar "M.insert") (EVar "at")) (ERecordCreate "PackageMethod" ((fa "pmMethod" (EApp (EVar "entryMethod") (EVar "entry"))) (fa "pmKey" (EApp (EVar "entryKey") (EVar "entry"))) (fa "pmArity" (EApp (EVar "entryValueArity") (EVar "entry")))))) (EVar "rows"))))))) (EVar "M.empty")) (EVar "impls"))))
(DTypeSig true "instanceRows" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "DeclFacts") (TyApp (TyCon "List") (TyCon "PackageInstance")))))
(DFunDef false "instanceRows" ((PVar "emission") (PVar "facts")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") (PVar "table"))) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "owner")) () (EListLit (ERecordCreate "PackageInstance" ((fa "owner" (EVar "owner")) (fa "key" (EVar "key")) (fa "iface" (EFieldAccess (EAnnot (EVar "table") (TyCon "InstanceTable")) "iface")) (fa "supers" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "table") "iface")) (EFieldAccess (EVar "facts") "factSupers")))) (fa "requirements" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookup") (EVar "key")) (EFieldAccess (EVar "facts") "factRequires")))) (fa "slots" (EApp (EVar "length") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "table") "iface")) (EFieldAccess (EFieldAccess (EVar "emission") "methodTables") "slots")))))))))))) (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "emission") "methodTables") "instances"))))
(DTypeSig false "targetDefects" (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "targetDefects" ((PVar "emission")) (EMatch (EFieldAccess (EVar "emission") "target") (arm (PCon "LlvmBackend") () (EMatch (EFieldAccess (EVar "emission") "wasmOnlyReach") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "package: a reach-filtered plan cannot describe the complete graph")))))) (arm PWild () (EListLit (ELit (LString "package: native exports require an LLVM emit plan"))))))
(DTypeSig false "bindingRows" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBinding")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBinding")))))))
(DFunDef false "bindingRows" (PWild (PList) (PVar "rows")) (EApp (EVar "Ok") (EVar "rows")))
(DFunDef false "bindingRows" ((PVar "facts") (PCons (PCon "CBind" (PVar "coreName") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "rows")) (EIf (EBinOp "==" (EVar "coreName") (ELit (LString "main"))) (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EVar "rows")) (ELet false (PVar "origin") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "omLookup") (EVar "coreName")) (EFieldAccess (EVar "origins") "functions")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bindingKind") (EVar "coreName")) (EVar "clauses"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindingIdentity") (EVar "coreName")) (EVar "kind")) (EVar "origin"))) (ELam ((PVar "identity")) (EMatch (EVar "identity") (arm (PCon "None") () (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EVar "rows"))) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "name"))) () (EBlock (DoLet false false (PVar "key") (ETuple (EVar "owner") (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "rows")) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "package: duplicate export `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EApp (EApp (EApp (EApp (EApp (EVar "PackageBinding") (EVar "owner")) (EVar "name")) (EVar "coreName")) (EVar "kind")) (EApp (EVar "bindingDicts") (EVar "clauses")))) (EVar "rows")))))))))))))))
(DTypeSig false "bindingDicts" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "bindingDicts" ((PCons (PCon "CClause" (PVar "parameters") PWild) PWild)) (EApp (EVar "leadingDictParams") (EVar "parameters")))
(DFunDef false "bindingDicts" ((PList)) (ELit (LInt 0)))
(DTypeSig false "bindingIdentity" (TyFun (TyCon "String") (TyFun (TyCon "PackageBindingKind") (TyFun (TyApp (TyCon "Option") (TyCon "SymbolOrigin")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "bindingIdentity" (PWild (PCon "PackageGlobal") (PCon "Some" (PCon "ModuleOrigin" PWild (PLit (LString "main"))))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "bindingIdentity" (PWild (PCon "PackageFunction" PWild) (PCon "Some" (PCon "GeneratedOrigin" PWild PWild))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "bindingIdentity" ((PVar "coreName") PWild (PCon "Some" (PCon "ModuleOrigin" (PVar "owner") (PVar "name")))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "owner") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString "")))) (EBinOp "==" (EVar "coreName") (ELit (LString "")))) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: empty binding identity for `")) (EApp (EVar "$core.display") (EVar "coreName"))) (ELit (LString "`"))))) (EApp (EVar "Ok") (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name"))))))
(DFunDef false "bindingIdentity" ((PVar "coreName") PWild PWild) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: binding `")) (EApp (EVar "$core.display") (EVar "coreName"))) (ELit (LString "` has no declaring module"))))))
(DTypeSig true "bindingKind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PackageBindingKind")))))
(DFunDef false "bindingKind" ((PVar "name") (PList)) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: binding `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has no clauses"))))))
(DFunDef false "bindingKind" (PWild (PList (PCon "CClause" (PList) PWild))) (EApp (EVar "Ok") (EVar "PackageGlobal")))
(DFunDef false "bindingKind" ((PVar "name") (PCons (PCon "CClause" (PVar "parameters") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "length") (EVar "parameters"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "all") (ELam ((PVar "clause")) (EMatch (EVar "clause") (arm (PCon "CClause" (PVar "other") PWild) () (EBinOp "==" (EApp (EVar "length") (EVar "other")) (EVar "arity")))))) (EVar "rest"))) (EApp (EVar "Ok") (EApp (EVar "PackageFunction") (EVar "arity"))) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: inconsistent physical arity for `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))))))
(DTypeSig true "exportRowsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "PackageBinding")))))
(DFunDef false "exportRowsFor" ((PVar "libs") (PVar "plan")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageBinding")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "owner")) (EVar "owners"))))) (EFieldAccess (EVar "plan") "bindings")))))
(DTypeSig true "instanceRowsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "PackageInstance")))))
(DFunDef false "instanceRowsFor" ((PVar "libs") (PVar "plan")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "owner")) (EVar "owners"))))) (EFieldAccess (EVar "plan") "instances")))))
(DTypeSig true "importedInstanceKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedInstanceKeys" ((PVar "libs") (PVar "plan") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EAnnot (EVar "row") (TyCon "PackageInstance")) "key"))) (EApp (EApp (EVar "instanceRowsFor") (EVar "libs")) (EVar "plan")))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoLet false false (PVar "importedSet") (EApp (EApp (EVar "omFromNames") (EVar "imported")) (EVar "omEmpty"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "owners")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "importedSet"))))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EApp (EVar "Ok") (EVar "imported"))) (arm (PCons (PVar "key") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "library instance ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " has no native instance row")))))))))
(DTypeSig true "validatePackagePlan" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "validatePackagePlan" ((PVar "emission") (PVar "program") (PVar "candidate")) (EMatch (EApp (EApp (EVar "planPackage") (EVar "emission")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EVar "defects")) (arm (PCon "Ok" (PVar "expected")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "bindings") (EFieldAccess (EVar "expected") "bindings")) (EListLit) (EListLit (ELit (LString "package: binding exports disagree with Core")))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "methods") (EFieldAccess (EVar "expected") "methods")) (EListLit) (EListLit (ELit (LString "package: method exports disagree with impl groups"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "initializers") (EFieldAccess (EVar "expected") "initializers")) (EListLit) (EListLit (ELit (LString "package: initializer order disagrees with the global plan"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "instances") (EFieldAccess (EVar "expected") "instances")) (EListLit) (EListLit (ELit (LString "package: instance exports disagree with method tables"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "InstanceTable" true))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false) (mem "validateGlobalInit" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "validateImplGroups" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "validateIdentityPlan" false) (mem "renderIdentityDefect" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" false) (mem "DeclFacts" false) (mem "implOwner" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryValueArity" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseAlias ("map") "M"))
(DData Public "PackageBindingKind" () ((variant "PackageFunction" (ConPos (TyCon "Int"))) (variant "PackageGlobal" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PackageBindingKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PackageFunction" (PVar "$der$a0")) (PCon "PackageFunction" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "PackageGlobal") (PCon "PackageGlobal")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PackageBindingKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PackageFunction" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "PackageFunction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "PackageGlobal") () (ELit (LString "PackageGlobal")))))))
(DData Public "PackageBinding" () ((variant "PackageBinding" (ConNamed (field "owner" (TyCon "String")) (field "name" (TyCon "String")) (field "coreName" (TyCon "String")) (field "kind" (TyCon "PackageBindingKind")) (field "dicts" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PackageBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PackageBinding" ((rf "owner" (PVar "$der$a0")) (rf "name" (PVar "$der$a1")) (rf "coreName" (PVar "$der$a2")) (rf "kind" (PVar "$der$a3")) (rf "dicts" (PVar "$der$a4"))) false) (PRec "PackageBinding" ((rf "owner" (PVar "$der$b0")) (rf "name" (PVar "$der$b1")) (rf "coreName" (PVar "$der$b2")) (rf "kind" (PVar "$der$b3")) (rf "dicts" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "PackageBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PackageBinding" ((rf "owner" (PVar "$der$a0")) (rf "name" (PVar "$der$a1")) (rf "coreName" (PVar "$der$a2")) (rf "kind" (PVar "$der$a3")) (rf "dicts" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageBinding {")) (ELit (LString " owner = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", name = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", coreName = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", dicts = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "PackageInstance" () ((variant "PackageInstance" (ConNamed (field "owner" (TyCon "String")) (field "key" (TyCon "String")) (field "iface" (TyCon "String")) (field "supers" (TyCon "Int")) (field "requirements" (TyCon "Int")) (field "slots" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PackageInstance")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PackageInstance" ((rf "owner" (PVar "$der$a0")) (rf "key" (PVar "$der$a1")) (rf "iface" (PVar "$der$a2")) (rf "supers" (PVar "$der$a3")) (rf "requirements" (PVar "$der$a4")) (rf "slots" (PVar "$der$a5"))) false) (PRec "PackageInstance" ((rf "owner" (PVar "$der$b0")) (rf "key" (PVar "$der$b1")) (rf "iface" (PVar "$der$b2")) (rf "supers" (PVar "$der$b3")) (rf "requirements" (PVar "$der$b4")) (rf "slots" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "PackageInstance")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PackageInstance" ((rf "owner" (PVar "$der$a0")) (rf "key" (PVar "$der$a1")) (rf "iface" (PVar "$der$a2")) (rf "supers" (PVar "$der$a3")) (rf "requirements" (PVar "$der$a4")) (rf "slots" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageInstance {")) (ELit (LString " owner = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", key = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", iface = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", supers = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", requirements = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", slots = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "PackageMethod" () ((variant "PackageMethod" (ConNamed (field "pmMethod" (TyCon "String")) (field "pmKey" (TyCon "String")) (field "pmArity" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PackageMethod")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PackageMethod" ((rf "pmMethod" (PVar "$der$a0")) (rf "pmKey" (PVar "$der$a1")) (rf "pmArity" (PVar "$der$a2"))) false) (PRec "PackageMethod" ((rf "pmMethod" (PVar "$der$b0")) (rf "pmKey" (PVar "$der$b1")) (rf "pmArity" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "PackageMethod")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PackageMethod" ((rf "pmMethod" (PVar "$der$a0")) (rf "pmKey" (PVar "$der$a1")) (rf "pmArity" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackageMethod {")) (ELit (LString " pmMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", pmKey = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", pmArity = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "PackagePlan" () ((variant "PackagePlan" (ConNamed (field "bindings" (TyApp (TyCon "List") (TyCon "PackageBinding"))) (field "methods" (TyApp (TyCon "List") (TyCon "PackageMethod"))) (field "initializers" (TyApp (TyCon "List") (TyCon "String"))) (field "instances" (TyApp (TyCon "List") (TyCon "PackageInstance")))))) ())
(DImpl true "Eq" ((TyCon "PackagePlan")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PackagePlan" ((rf "bindings" (PVar "$der$a0")) (rf "methods" (PVar "$der$a1")) (rf "initializers" (PVar "$der$a2")) (rf "instances" (PVar "$der$a3"))) false) (PRec "PackagePlan" ((rf "bindings" (PVar "$der$b0")) (rf "methods" (PVar "$der$b1")) (rf "initializers" (PVar "$der$b2")) (rf "instances" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "PackagePlan")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PackagePlan" ((rf "bindings" (PVar "$der$a0")) (rf "methods" (PVar "$der$a1")) (rf "initializers" (PVar "$der$a2")) (rf "instances" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PackagePlan {")) (ELit (LString " bindings = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", methods = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", initializers = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", instances = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "planPackage" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PackagePlan")))))
(DFunDef false "planPackage" ((PVar "emission") (PVar "program")) (EBlock (DoLet false false (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "program")) (DoLet false false (PVar "defects") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "targetDefects") (EVar "emission")) (EMatch (EFieldAccess (EVar "emission") "identity") (arm (PCon "Err" (PVar "faults")) () (EApp (EApp (EMethodRef "map") (EVar "renderIdentityDefect")) (EVar "faults"))) (arm (PCon "Ok" (PVar "identity")) () (EApp (EApp (EMethodRef "map") (EVar "renderIdentityDefect")) (EApp (EApp (EVar "validateIdentityPlan") (EVar "program")) (EVar "identity")))))) (EApp (EApp (EVar "validateGlobalInit") (EVar "program")) (EFieldAccess (EVar "emission") "globalInit"))) (EApp (EApp (EVar "validateImplGroups") (EVar "impls")) (EFieldAccess (EVar "emission") "implGroups")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "defects"))) (EApp (EVar "Err") (EVar "defects")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "binds")) (EVar "M.empty"))) (ELam ((PVar "bindings")) (EApp (EVar "Ok") (ERecordCreate "PackagePlan" ((fa "bindings" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "M.entries") (EVar "bindings")))) (fa "methods" (EApp (EVar "methodRows") (EVar "impls"))) (fa "initializers" (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "emission") "globalInit")))) (fa "instances" (EApp (EApp (EVar "instanceRows") (EVar "emission")) (EVar "facts"))))))))))))
(DTypeSig true "methodRows" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "PackageMethod"))))
(DFunDef false "methodRows" ((PVar "impls")) (EApp (EVar "M.values") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "rows") (PVar "entry")) (EBlock (DoLet false false (PVar "at") (ETuple (EApp (EVar "entryMethod") (EVar "entry")) (EApp (EVar "entryKey") (EVar "entry")))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "at")) (EVar "rows")) (EVar "rows") (EApp (EApp (EApp (EVar "M.insert") (EVar "at")) (ERecordCreate "PackageMethod" ((fa "pmMethod" (EApp (EVar "entryMethod") (EVar "entry"))) (fa "pmKey" (EApp (EVar "entryKey") (EVar "entry"))) (fa "pmArity" (EApp (EVar "entryValueArity") (EVar "entry")))))) (EVar "rows"))))))) (EVar "M.empty")) (EVar "impls"))))
(DTypeSig true "instanceRows" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "DeclFacts") (TyApp (TyCon "List") (TyCon "PackageInstance")))))
(DFunDef false "instanceRows" ((PVar "emission") (PVar "facts")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") (PVar "table"))) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "owner")) () (EListLit (ERecordCreate "PackageInstance" ((fa "owner" (EVar "owner")) (fa "key" (EVar "key")) (fa "iface" (EFieldAccess (EAnnot (EVar "table") (TyCon "InstanceTable")) "iface")) (fa "supers" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "table") "iface")) (EFieldAccess (EVar "facts") "factSupers")))) (fa "requirements" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookup") (EVar "key")) (EFieldAccess (EVar "facts") "factRequires")))) (fa "slots" (EApp (EMethodRef "length") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "table") "iface")) (EFieldAccess (EFieldAccess (EVar "emission") "methodTables") "slots")))))))))))) (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "emission") "methodTables") "instances"))))
(DTypeSig false "targetDefects" (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "targetDefects" ((PVar "emission")) (EMatch (EFieldAccess (EVar "emission") "target") (arm (PCon "LlvmBackend") () (EMatch (EFieldAccess (EVar "emission") "wasmOnlyReach") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "package: a reach-filtered plan cannot describe the complete graph")))))) (arm PWild () (EListLit (ELit (LString "package: native exports require an LLVM emit plan"))))))
(DTypeSig false "bindingRows" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBinding")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "PackageBinding")))))))
(DFunDef false "bindingRows" (PWild (PList) (PVar "rows")) (EApp (EVar "Ok") (EVar "rows")))
(DFunDef false "bindingRows" ((PVar "facts") (PCons (PCon "CBind" (PVar "coreName") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "rows")) (EIf (EBinOp "==" (EVar "coreName") (ELit (LString "main"))) (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EVar "rows")) (ELet false (PVar "origin") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "omLookup") (EVar "coreName")) (EFieldAccess (EVar "origins") "functions")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "bindingKind") (EVar "coreName")) (EVar "clauses"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindingIdentity") (EVar "coreName")) (EVar "kind")) (EVar "origin"))) (ELam ((PVar "identity")) (EMatch (EVar "identity") (arm (PCon "None") () (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EVar "rows"))) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "name"))) () (EBlock (DoLet false false (PVar "key") (ETuple (EVar "owner") (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EVar "rows")) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "package: duplicate export `")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (EApp (EApp (EApp (EVar "bindingRows") (EVar "facts")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EApp (EApp (EApp (EApp (EApp (EVar "PackageBinding") (EVar "owner")) (EVar "name")) (EVar "coreName")) (EVar "kind")) (EApp (EVar "bindingDicts") (EVar "clauses")))) (EVar "rows")))))))))))))))
(DTypeSig false "bindingDicts" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "bindingDicts" ((PCons (PCon "CClause" (PVar "parameters") PWild) PWild)) (EApp (EVar "leadingDictParams") (EVar "parameters")))
(DFunDef false "bindingDicts" ((PList)) (ELit (LInt 0)))
(DTypeSig false "bindingIdentity" (TyFun (TyCon "String") (TyFun (TyCon "PackageBindingKind") (TyFun (TyApp (TyCon "Option") (TyCon "SymbolOrigin")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "bindingIdentity" (PWild (PCon "PackageGlobal") (PCon "Some" (PCon "ModuleOrigin" PWild (PLit (LString "main"))))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "bindingIdentity" (PWild (PCon "PackageFunction" PWild) (PCon "Some" (PCon "GeneratedOrigin" PWild PWild))) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "bindingIdentity" ((PVar "coreName") PWild (PCon "Some" (PCon "ModuleOrigin" (PVar "owner") (PVar "name")))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "owner") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString "")))) (EBinOp "==" (EVar "coreName") (ELit (LString "")))) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: empty binding identity for `")) (EApp (EVar "$core.display") (EVar "coreName"))) (ELit (LString "`"))))) (EApp (EVar "Ok") (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "name"))))))
(DFunDef false "bindingIdentity" ((PVar "coreName") PWild PWild) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: binding `")) (EApp (EVar "$core.display") (EVar "coreName"))) (ELit (LString "` has no declaring module"))))))
(DTypeSig true "bindingKind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PackageBindingKind")))))
(DFunDef false "bindingKind" ((PVar "name") (PList)) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: binding `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has no clauses"))))))
(DFunDef false "bindingKind" (PWild (PList (PCon "CClause" (PList) PWild))) (EApp (EVar "Ok") (EVar "PackageGlobal")))
(DFunDef false "bindingKind" ((PVar "name") (PCons (PCon "CClause" (PVar "parameters") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "arity") (EApp (EMethodRef "length") (EVar "parameters"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (ELam ((PVar "clause")) (EMatch (EVar "clause") (arm (PCon "CClause" (PVar "other") PWild) () (EBinOp "==" (EApp (EMethodRef "length") (EVar "other")) (EVar "arity")))))) (EVar "rest"))) (EApp (EVar "Ok") (EApp (EVar "PackageFunction") (EVar "arity"))) (EApp (EVar "Err") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "package: inconsistent physical arity for `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))))))
(DTypeSig true "exportRowsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "PackageBinding")))))
(DFunDef false "exportRowsFor" ((PVar "libs") (PVar "plan")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageBinding")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "owner")) (EVar "owners"))))) (EFieldAccess (EVar "plan") "bindings")))))
(DTypeSig true "instanceRowsFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "PackageInstance")))))
(DFunDef false "instanceRowsFor" ((PVar "libs") (PVar "plan")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "owner")) (EVar "owners"))))) (EFieldAccess (EVar "plan") "instances")))))
(DTypeSig true "importedInstanceKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedInstanceKeys" ((PVar "libs") (PVar "plan") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EAnnot (EVar "row") (TyCon "PackageInstance")) "key"))) (EApp (EApp (EVar "instanceRowsFor") (EVar "libs")) (EVar "plan")))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoLet false false (PVar "importedSet") (EApp (EApp (EVar "omFromNames") (EVar "imported")) (EVar "omEmpty"))) (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "owners")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "importedSet"))))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoExpr (EMatch (EVar "missing") (arm (PList) () (EApp (EVar "Ok") (EVar "imported"))) (arm (PCons (PVar "key") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "library instance ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " has no native instance row")))))))))
(DTypeSig true "validatePackagePlan" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "validatePackagePlan" ((PVar "emission") (PVar "program") (PVar "candidate")) (EMatch (EApp (EApp (EVar "planPackage") (EVar "emission")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EVar "defects")) (arm (PCon "Ok" (PVar "expected")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "bindings") (EFieldAccess (EVar "expected") "bindings")) (EListLit) (EListLit (ELit (LString "package: binding exports disagree with Core")))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "methods") (EFieldAccess (EVar "expected") "methods")) (EListLit) (EListLit (ELit (LString "package: method exports disagree with impl groups"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "initializers") (EFieldAccess (EVar "expected") "initializers")) (EListLit) (EListLit (ELit (LString "package: initializer order disagrees with the global plan"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "candidate") "instances") (EFieldAccess (EVar "expected") "instances")) (EListLit) (EListLit (ELit (LString "package: instance exports disagree with method tables"))))))))
