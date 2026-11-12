# META
source_lines=376
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{EmitFault(..), EmitState, reference}
import backend.bc_frames.{layoutFunction}
import backend.bc_object.{Reference(..)}
import frontend.ast.{Pat(..), RecPatField(..), Route(..)}
import ir.core_ir.{
  CArm(..), CBind(..), CClause(..), CExpr(..), CGuard(..), CImplBody(..),
  CImplEntry(..), CProgram(..), CStmt(..), DeclFacts, MethodEvidence(..),
  entryIface, entryKey, entryMethod, entryParts, isModuleMain,
  leadingDictParams, originModule
}
import ir.core_walk.{foldExpr}
import map as M
import list.{reverse}
import string as S
import support.ordmap.{omLookup}
import types.symbol_origins.{CoreSymbolOrigins(..), SymbolOrigin(..)}

public export data NativeSelection = NativeSelection {
  name : String,
  owner : String,
  arity : Int,
}

export
partitionNativeBindings : String ->
  DeclFacts ->
  List CBind ->
  List String ->
  Result EmitFault (List CBind, List NativeSelection)
partitionNativeBindings moduleName facts binds names = start ()
  where
    start () =
      if isEmpty names then
        Ok (binds, [])
      else do
        selected <- selectNames names empty
        go binds selected selected [] []
    selectNames [] selected = Ok selected
    selectNames (name :: rest) selected =
      if M.has name selected then
        Err (EmitFault name "duplicate native selection")
      else
        selectNames rest (M.set name () selected)
    go [] _ remaining locals natives = match M.keys remaining
      name :: _ =>
        Err (EmitFault name "native selection is not a top-level binding")
      [] => Ok (reverse locals, reverse natives)
    go ((bind@(CBind name clauses _ _)) :: rest) selected remaining locals natives =
      if not (M.has name selected) then
        go rest selected remaining (bind :: locals) natives
      else if not (M.has name remaining) then
        Err (EmitFault name "duplicate native binding")
      else do
        frame <- mapErr
          (faults => EmitFault name (display faults))
          (layoutFunction clauses)
        if not (isEmpty frame.captures) then
          Err (EmitFault name "native selection requires a closed binding")
        else if frame.argumentCount == 0 && isEntryPoint facts name then
          Err (EmitFault name "native selection cannot be a module's main")
        else if takesDictionary clauses then
          Err
            (EmitFault
              name
              "native selection cannot take a dictionary parameter")
        else
          let origin = originModule facts name
          let owner = if origin == "" then moduleName else origin
          let native = NativeSelection name owner frame.argumentCount
          go rest selected (M.delete name remaining) locals (native :: natives)

-- A selection of arity 0 is a global value the native half initialises: bytecode
-- reads its cell through a `GlobalImport` and never builds a copy of it.
export
reserveNativeReferences : EmitState -> List NativeSelection -> Unit
reserveNativeReferences _ [] = ()
reserveNativeReferences state (native :: rest) =
  if native.arity == 0 then
    let index = reference state (GlobalImport native.owner native.name)
    state.globalValues := M.set native.name index !state.globalValues
  else
    let index =
      reference state (NativeFunction native.owner native.name native.arity)
    state.globals := M.set native.name (index, native.arity) !state.globals
  reserveNativeReferences state rest

-- The core names a module of [libs] owns that `partitionNativeBindings` accepts:
-- closed functions with arguments and closed values other than a `main`.
export
nativeNamesOwnedBy : List String -> DeclFacts -> List CBind -> List String
nativeNamesOwnedBy libs facts binds =
  flatMap
    ((bind@(CBind name clauses _ _)) =>
      if isLibrary libs (originModule facts name)
        && acceptedShape facts name clauses then
        [name]
      else
        [])
    binds

acceptedShape : DeclFacts -> String -> List CClause -> Bool
acceptedShape facts name clauses = match layoutFunction clauses
  Ok frame =>
    isEmpty frame.captures
      && not (frame.argumentCount == 0 && isEntryPoint facts name)
      && not (takesDictionary clauses)
  Err _ => False

isEntryPoint : DeclFacts -> String -> Bool
isEntryPoint facts name = name == "main" || isModuleMain facts name

-- A dictionary the bytecode half allocates is not a native dictionary, so a
-- function taking one stays in bytecode (C3) until impls cross the boundary.
takesDictionary : List CClause -> Bool
takesDictionary clauses =
  any ((CClause pats _) => leadingDictParams pats > 0) clauses

isLibrary : List String -> String -> Bool
isLibrary libs mid = mid /= "" && elem mid libs

-- One thing the bytecode half would leave to the native half: its rule class
-- (C1..C6), the key a reference from outside L finds it by (a core name, an
-- instance key or a type name), and a label for the report.
public export data CensusItem = CensusItem {
  rule : String,
  key : String,
  label : String,
}

-- Rule class and count, for the classes with at least one item.
export
splitCensus : List String -> CProgram -> List (String, Int)
splitCensus libs program =
  let items = censusItems libs program
  flatMap
    (rule => match count (item => item.rule == rule) items
      0 => []
      n => [(rule, n)])
    ["C1", "C2", "C3", "C4", "C5", "C6"]

-- Every L-owned binding and impl entry, and every L-owned type that code outside
-- L constructs or matches.
export
censusItems : List String -> CProgram -> List CensusItem
censusItems libs (program@(CProgram binds _ ctorTypes impls _ facts)) =
  flatMap (classifyBind libs facts) binds
    ++ flatMap (classifyImpl libs facts ctorTypes) impls
    ++ typeItems libs facts ctorTypes (outsideRefs libs program)

-- The items code outside L mentions directly: what blocks running the program
-- split while the item's class cannot cross.
export
censusBlockers : List String -> CProgram -> List CensusItem
censusBlockers libs program =
  let refs = outsideRefs libs program
  filter
    (item => item.rule == "C5" || elem item.key refs)
    (censusItems libs program)

-- Every name code outside L mentions: bindings, instance keys and constructors.
outsideRefs : List String -> CProgram -> List String
outsideRefs libs (CProgram binds _ ctorTypes impls _ facts) =
  flatMap
      ((bind@(CBind _ clauses _ _)) =>
        if bindOutside libs facts bind then clausesRefs clauses else [])
      binds
    ++ flatMap
      (entry =>
        if implOutside libs facts ctorTypes entry then
          let (pats, body) = entryParts entry
          clausesRefs [CClause pats body]
        else
          [])
      impls

originOfName : DeclFacts -> String -> Option SymbolOrigin
originOfName facts name = do
  origins <- facts.factSymbolOrigins
  omLookup name origins.functions

-- The module a generated binding was made from: a `lifted-local` name is
-- `<local>$<module>$<k>$lb` and a dictionary worker's is `$specialize$<len>:<name>..`.
generatedSource : DeclFacts -> String -> String -> Option String
generatedSource _ "lifted-local" name = match reverse (S.split "$" name)
  "lb" :: _ :: mid :: _ => Some mid
  _ => None
generatedSource facts "dictionary-worker" name = do
  rest <- S.stripPrefix "$specialize$" name
  colon <- S.indexOf ":" rest
  width <- S.toInt (S.take colon rest)
  Some (originModule facts (S.take width (S.drop (colon + 1) rest)))
generatedSource _ _ _ = None

-- A binding's owning module, or the module a generated binding came from.
sourceModule : DeclFacts -> String -> Option String
sourceModule facts name = match originOfName facts name
  Some (ModuleOrigin mid _) => Some mid
  Some (GeneratedOrigin family _) => generatedSource facts family name
  _ => None

bindOutside : List String -> DeclFacts -> CBind -> Bool
bindOutside libs facts (CBind name _ _ _) = match sourceModule facts name
  Some mid => not (isLibrary libs mid)
  None => False

classifyBind : List String -> DeclFacts -> CBind -> List CensusItem
classifyBind libs facts (CBind name clauses _ _) =
  let item = rule label => [CensusItem rule name label]
  match originOfName facts name
    Some (ModuleOrigin mid _) =>
      if not (isLibrary libs mid) then
        []
      else match layoutFunction clauses
        Err _ => item "C6" "layout fault: \{name}"
        Ok frame =>
          if frame.argumentCount == 0 then
            item "C2" name
          else if takesDictionary clauses then
            item "C3" name
          else if isEmpty frame.captures then
            item "C1" name
          else
            item "C6" "capturing top-level: \{name}"
    Some (GeneratedOrigin family _) => match generatedSource facts family name
      Some mid =>
        if isLibrary libs mid then item "C4" "\{family}: \{name}" else []
      None => item "C6" "unattributed \{family}: \{name}"
    Some (SingleOrigin _) => item "C6" "single-origin binding: \{name}"
    Some (BuiltinOrigin tag) => item "C6" "builtin \{tag}: \{name}"
    None => item "C6" "binding with no origin: \{name}"

-- An impl lives in a module that sees both its interface and its head type, so
-- it is library-owned when both are. Core keeps no impl owner: an orphan impl a
-- user module writes for two library names is counted as library-owned.
implModules : DeclFacts ->
  List (String, String) ->
  CImplEntry ->
  (String, String)
implModules facts ctorTypes entry =
  (ifaceModule (entryIface entry), typeModule facts ctorTypes (entryTag entry))

entryTag : CImplEntry -> String
entryTag (CImplEntry _ _ _ (CImplTagged tag _ _ _ _ _ _)) = tag
entryTag (CImplEntry _ _ _ (CImplDefault _ tag _ _ _ _ _)) = tag

ifaceModule : String -> String
ifaceModule word = match S.indexOf "::" word
  Some i => S.take i word
  None => ""

-- The module of a head type: a constructor's origin, else the `module.Type`
-- qualification, else core (a primitive or tuple).
typeModule : DeclFacts -> List (String, String) -> String -> String
typeModule facts ctorTypes tag = match find ((_, ty) => ty == tag) ctorTypes
  Some (ctor, _) => optionOr "core" (constructorModule facts tag ctor)
  None => match S.lastIndexOf "." tag
    Some i => S.take i tag
    None => "core"

constructorModule : DeclFacts -> String -> String -> Option String
constructorModule facts ty ctor = do
  origins <- facts.factSymbolOrigins
  rows <- omLookup ty origins.constructors
  match omLookup ctor rows
    Some (ModuleOrigin mid _) => Some mid
    _ => None

implOutside : List String ->
  DeclFacts ->
  List (String, String) ->
  CImplEntry ->
  Bool
implOutside libs facts ctorTypes entry =
  let (ifaceMod, typeMod) = implModules facts ctorTypes entry
  not (isLibrary libs ifaceMod && isLibrary libs typeMod)

classifyImpl : List String ->
  DeclFacts ->
  List (String, String) ->
  CImplEntry ->
  List CensusItem
classifyImpl libs facts ctorTypes entry =
  let (ifaceMod, _) = implModules facts ctorTypes entry
  let label = "\{entryMethod entry} @ \{entryKey entry}"
  let item = rule text => [CensusItem rule (entryKey entry) text]
  if ifaceMod == "" then
    item "C6" "impl with unqualified interface: \{label}"
  else if implOutside libs facts ctorTypes entry then
    []
  else match entry
    CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ _) => item "C3" label
    CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ _) =>
      item "C4" "default-method instance: \{label}"

-- One C5 item per L-owned type with a constructor in [refs].
typeItems : List String ->
  DeclFacts ->
  List (String, String) ->
  List String ->
  List CensusItem
typeItems libs facts ctorTypes refs =
  let hit =
    filter
      ((ctor, ty) =>
        elem ctor refs && isLibrary libs (typeModule facts ctorTypes ty))
      ctorTypes
  map
    (ty => CensusItem "C5" ty "type \{ty} (\{typeModule facts ctorTypes ty})")
    (unique (map snd hit))

unique : List String -> List String
unique xs = M.keys (M.fromList (map (x => (x, ())) xs))

-- ── references ───────────────────────────────────────────────────────────────

clausesRefs : List CClause -> List String
clausesRefs clauses =
  flatMap
    ((CClause pats body) =>
      flatMap patRefs pats ++ foldExpr (acc e => acc ++ nodeRefs e) [] body)
    clauses

patRefs : Pat -> List String
patRefs (PCon name ps) = name :: flatMap patRefs ps
patRefs (PCons a b) = patRefs a ++ patRefs b
patRefs (PTuple ps) = flatMap patRefs ps
patRefs (PList ps) = flatMap patRefs ps
patRefs (PAs _ _ _ p) = patRefs p
patRefs (POr ps) = flatMap patRefs ps
patRefs (PRec name fields _) = name :: flatMap fieldRefs fields
patRefs (PAnn p _) = patRefs p
patRefs (PVar _ _ _) = []
patRefs PWild = []
patRefs (PLit _) = []
patRefs (PRng _ _ _) = []

fieldRefs : RecPatField -> List String
fieldRefs (RecPatField _ _ _ (Some p)) = patRefs p
fieldRefs _ = []

routeRefs : Route -> List String
routeRefs (RKey word reqs sups) = word :: flatMap routeRefs (reqs ++ sups)
routeRefs (RProj r _) = routeRefs r
routeRefs _ = []

armRefs : CArm -> List String
armRefs (CArm p guards _) = patRefs p ++ flatMap guardRefs guards
armRefs (CArmAlt p guards _) = patRefs p ++ flatMap guardRefs guards

guardRefs : CGuard -> List String
guardRefs (CGBind p _) = patRefs p
guardRefs _ = []

-- What the node itself names; foldExpr visits the children.
nodeRefs : CExpr -> List String
nodeRefs (CVar name _) = [name]
nodeRefs (CLam pats _) = flatMap patRefs pats
nodeRefs (CLet _ p _ _) = patRefs p
nodeRefs (CLetGroup binds _) =
  flatMap
    ((CBind _ clauses _ _) =>
      flatMap ((CClause pats _) => flatMap patRefs pats) clauses)
    binds
nodeRefs (CMatch _ arms) = flatMap armRefs arms
nodeRefs (CDecision _ arms _) = flatMap armRefs arms
nodeRefs (CRecord name _) = [name]
nodeRefs (CVariantUpdate name _ _) = [name]
nodeRefs (CBlock stmts) = flatMap stmtRefs stmts
nodeRefs (CMethod _ ev) =
  flatMap routeRefs (ev.meDispatch :: ev.mePrereqs ++ ev.meContext)
nodeRefs (CDict name routes) = name :: flatMap routeRefs routes
nodeRefs _ = []

stmtRefs : CStmt -> List String
stmtRefs (CSLet _ p _) = patRefs p
stmtRefs _ = []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitFault" true) (mem "EmitState" false) (mem "reference" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "layoutFunction" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "RecPatField" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "entryIface" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "isModuleMain" false) (mem "leadingDictParams" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "CoreSymbolOrigins" true) (mem "SymbolOrigin" true))))
(DData Public "NativeSelection" () ((variant "NativeSelection" (ConNamed (field "name" (TyCon "String")) (field "owner" (TyCon "String")) (field "arity" (TyCon "Int"))))) ())
(DTypeSig true "partitionNativeBindings" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))))))
(DFunDef false "partitionNativeBindings" ((PVar "moduleName") (PVar "facts") (PVar "binds") (PVar "names")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EIf (EApp (EVar "isEmpty") (EVar "names")) (EApp (EVar "Ok") (ETuple (EVar "binds") (EListLit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectNames") (EVar "names")) (EVar "empty"))) (ELam ((PVar "selected")) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "binds")) (EVar "selected")) (EVar "selected")) (EListLit)) (EListLit))))))) (lgb "selectNames" (clause ((PList) (PVar "selected")) (EApp (EVar "Ok") (EVar "selected"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "selected")) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native selection")))) (EApp (EApp (EVar "selectNames") (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "selected")))))) (lgb "go" (clause ((PList) PWild (PVar "remaining") (PVar "locals") (PVar "natives")) (EMatch (EApp (EVar "M.keys") (EVar "remaining")) (arm (PCons (PVar "name") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection is not a top-level binding"))))) (arm (PList) () (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "locals")) (EApp (EVar "reverse") (EVar "natives"))))))) (clause ((PCons (PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (PVar "rest")) (PVar "selected") (PVar "remaining") (PVar "locals") (PVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EVar "remaining")) (EBinOp "::" (EVar "bind") (EVar "locals"))) (EVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "remaining"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native binding")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "faults")) (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EVar "display") (EVar "faults"))))) (EApp (EVar "layoutFunction") (EVar "clauses")))) (ELam ((PVar "frame")) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "captures"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection requires a closed binding")))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "isEntryPoint") (EVar "facts")) (EVar "name"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection cannot be a module's main")))) (EIf (EApp (EVar "takesDictionary") (EVar "clauses")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection cannot take a dictionary parameter")))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (DoLet false false (PVar "owner") (EIf (EBinOp "==" (EVar "origin") (ELit (LString ""))) (EVar "moduleName") (EVar "origin"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EVar "NativeSelection") (EVar "name")) (EVar "owner")) (EFieldAccess (EVar "frame") "argumentCount"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EApp (EApp (EVar "M.delete") (EVar "name")) (EVar "remaining"))) (EVar "locals")) (EBinOp "::" (EVar "native") (EVar "natives"))))))))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "reserveNativeReferences" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "List") (TyCon "NativeSelection")) (TyCon "Unit"))))
(DFunDef false "reserveNativeReferences" (PWild (PList)) (ELit LUnit))
(DFunDef false "reserveNativeReferences" ((PVar "state") (PCons (PVar "native") (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "native") "arity") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EVar "GlobalImport") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "globalValues")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "native") "name")) (EVar "index")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EVar "NativeFunction") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")) (EFieldAccess (EVar "native") "arity")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "native") "name")) (ETuple (EVar "index") (EFieldAccess (EVar "native") "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))))))) (DoExpr (EApp (EApp (EVar "reserveNativeReferences") (EVar "state")) (EVar "rest")))))
(DTypeSig true "nativeNamesOwnedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeNamesOwnedBy" ((PVar "libs") (PVar "facts") (PVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (EApp (EApp (EApp (EVar "acceptedShape") (EVar "facts")) (EVar "name")) (EVar "clauses"))) (EListLit (EVar "name")) (EListLit)))) (EVar "binds")))
(DTypeSig false "acceptedShape" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))))
(DFunDef false "acceptedShape" ((PVar "facts") (PVar "name") (PVar "clauses")) (EMatch (EApp (EVar "layoutFunction") (EVar "clauses")) (arm (PCon "Ok" (PVar "frame")) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "captures")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "isEntryPoint") (EVar "facts")) (EVar "name"))))) (EApp (EVar "not") (EApp (EVar "takesDictionary") (EVar "clauses"))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "isEntryPoint" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isEntryPoint" ((PVar "facts") (PVar "name")) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name"))))
(DTypeSig false "takesDictionary" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "takesDictionary" ((PVar "clauses")) (EApp (EApp (EVar "any") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))) (EVar "clauses")))
(DTypeSig false "isLibrary" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLibrary" ((PVar "libs") (PVar "mid")) (EBinOp "&&" (EBinOp "/=" (EVar "mid") (ELit (LString ""))) (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "libs"))))
(DData Public "CensusItem" () ((variant "CensusItem" (ConNamed (field "rule" (TyCon "String")) (field "key" (TyCon "String")) (field "label" (TyCon "String"))))) ())
(DTypeSig true "splitCensus" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "splitCensus" ((PVar "libs") (PVar "program")) (EBlock (DoLet false false (PVar "items") (EApp (EApp (EVar "censusItems") (EVar "libs")) (EVar "program"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "rule")) (EMatch (EApp (EApp (EVar "count") (ELam ((PVar "item")) (EBinOp "==" (EFieldAccess (EVar "item") "rule") (EVar "rule")))) (EVar "items")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (EVar "rule") (EVar "n"))))))) (EListLit (ELit (LString "C1")) (ELit (LString "C2")) (ELit (LString "C3")) (ELit (LString "C4")) (ELit (LString "C5")) (ELit (LString "C6")))))))
(DTypeSig true "censusItems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CensusItem")))))
(DFunDef false "censusItems" ((PVar "libs") (PAs "program" (PCon "CProgram" (PVar "binds") PWild (PVar "ctorTypes") (PVar "impls") PWild (PVar "facts")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "classifyBind") (EVar "libs")) (EVar "facts"))) (EVar "binds")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "classifyImpl") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes"))) (EVar "impls"))) (EApp (EApp (EApp (EApp (EVar "typeItems") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes")) (EApp (EApp (EVar "outsideRefs") (EVar "libs")) (EVar "program")))))
(DTypeSig true "censusBlockers" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CensusItem")))))
(DFunDef false "censusBlockers" ((PVar "libs") (PVar "program")) (EBlock (DoLet false false (PVar "refs") (EApp (EApp (EVar "outsideRefs") (EVar "libs")) (EVar "program"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "item")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "item") "rule") (ELit (LString "C5"))) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "item") "key")) (EVar "refs"))))) (EApp (EApp (EVar "censusItems") (EVar "libs")) (EVar "program"))))))
(DTypeSig false "outsideRefs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "outsideRefs" ((PVar "libs") (PCon "CProgram" (PVar "binds") PWild (PVar "ctorTypes") (PVar "impls") PWild (PVar "facts"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PAs "bind" (PCon "CBind" PWild (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EApp (EVar "bindOutside") (EVar "libs")) (EVar "facts")) (EVar "bind")) (EApp (EVar "clausesRefs") (EVar "clauses")) (EListLit)))) (EVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EIf (EApp (EApp (EApp (EApp (EVar "implOutside") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes")) (EVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))) (EListLit)))) (EVar "impls"))))
(DTypeSig false "originOfName" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SymbolOrigin")))))
(DFunDef false "originOfName" ((PVar "facts") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "origins") "functions")))))
(DTypeSig false "generatedSource" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "generatedSource" (PWild (PLit (LString "lifted-local")) (PVar "name")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "S.split") (ELit (LString "$"))) (EVar "name"))) (arm (PCons (PLit (LString "lb")) (PCons PWild (PCons (PVar "mid") PWild))) () (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))
(DFunDef false "generatedSource" ((PVar "facts") (PLit (LString "dictionary-worker")) (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "S.stripPrefix") (ELit (LString "$specialize$"))) (EVar "name"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "S.indexOf") (ELit (LString ":"))) (EVar "rest"))) (ELam ((PVar "colon")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "S.toInt") (EApp (EApp (EVar "S.take") (EVar "colon")) (EVar "rest")))) (ELam ((PVar "width")) (EApp (EVar "Some") (EApp (EApp (EVar "originModule") (EVar "facts")) (EApp (EApp (EVar "S.take") (EVar "width")) (EApp (EApp (EVar "S.drop") (EBinOp "+" (EVar "colon") (ELit (LInt 1)))) (EVar "rest"))))))))))))
(DFunDef false "generatedSource" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "sourceModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceModule" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOfName") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "bindOutside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "bindOutside" ((PVar "libs") (PVar "facts") (PCon "CBind" (PVar "name") PWild PWild PWild)) (EMatch (EApp (EApp (EVar "sourceModule") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "classifyBind" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CensusItem"))))))
(DFunDef false "classifyBind" ((PVar "libs") (PVar "facts") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "item") (ELam ((PVar "rule") (PVar "label")) (EListLit (EApp (EApp (EApp (EVar "CensusItem") (EVar "rule")) (EVar "name")) (EVar "label"))))) (DoExpr (EMatch (EApp (EApp (EVar "originOfName") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid"))) (EListLit) (EMatch (EApp (EVar "layoutFunction") (EVar "clauses")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "layout fault: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "frame")) () (EIf (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "item") (ELit (LString "C2"))) (EVar "name")) (EIf (EApp (EVar "takesDictionary") (EVar "clauses")) (EApp (EApp (EVar "item") (ELit (LString "C3"))) (EVar "name")) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "captures")) (EApp (EApp (EVar "item") (ELit (LString "C1"))) (EVar "name")) (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "capturing top-level: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))))))) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EMatch (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name")) (arm (PCon "Some" (PVar "mid")) () (EIf (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")) (EApp (EApp (EVar "item") (ELit (LString "C4"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EListLit))) (arm (PCon "None") () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unattributed ")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (arm (PCon "Some" (PCon "SingleOrigin" PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "single-origin binding: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Some" (PCon "BuiltinOrigin" (PVar "tag"))) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "builtin ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "binding with no origin: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))))
(DTypeSig false "implModules" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "implModules" ((PVar "facts") (PVar "ctorTypes") (PVar "entry")) (ETuple (EApp (EVar "ifaceModule") (EApp (EVar "entryIface") (EVar "entry"))) (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EApp (EVar "entryTag") (EVar "entry")))))
(DTypeSig false "entryTag" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" (PVar "tag") PWild PWild PWild PWild PWild PWild))) (EVar "tag"))
(DFunDef false "entryTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild (PVar "tag") PWild PWild PWild PWild PWild))) (EVar "tag"))
(DTypeSig false "ifaceModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ifaceModule" ((PVar "word")) (EMatch (EApp (EApp (EVar "S.indexOf") (ELit (LString "::"))) (EVar "word")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "S.take") (EVar "i")) (EVar "word"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "typeModule" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "typeModule" ((PVar "facts") (PVar "ctorTypes") (PVar "tag")) (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple PWild (PVar "ty"))) (EBinOp "==" (EVar "ty") (EVar "tag")))) (EVar "ctorTypes")) (arm (PCon "Some" (PTuple (PVar "ctor") PWild)) () (EApp (EApp (EVar "optionOr") (ELit (LString "core"))) (EApp (EApp (EApp (EVar "constructorModule") (EVar "facts")) (EVar "tag")) (EVar "ctor")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "S.lastIndexOf") (ELit (LString "."))) (EVar "tag")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "S.take") (EVar "i")) (EVar "tag"))) (arm (PCon "None") () (ELit (LString "core")))))))
(DTypeSig false "constructorModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constructorModule" ((PVar "facts") (PVar "ty") (PVar "ctor")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EVar "origins") "constructors"))) (ELam ((PVar "rows")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ctor")) (EVar "rows")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "implOutside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyCon "Bool"))))))
(DFunDef false "implOutside" ((PVar "libs") (PVar "facts") (PVar "ctorTypes") (PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "ifaceMod") (PVar "typeMod")) (EApp (EApp (EApp (EVar "implModules") (EVar "facts")) (EVar "ctorTypes")) (EVar "entry"))) (DoExpr (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "ifaceMod")) (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "typeMod")))))))
(DTypeSig false "classifyImpl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "CensusItem")))))))
(DFunDef false "classifyImpl" ((PVar "libs") (PVar "facts") (PVar "ctorTypes") (PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "ifaceMod") PWild) (EApp (EApp (EApp (EVar "implModules") (EVar "facts")) (EVar "ctorTypes")) (EVar "entry"))) (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString " @ "))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString "")))) (DoLet false false (PVar "item") (ELam ((PVar "rule") (PVar "text")) (EListLit (EApp (EApp (EApp (EVar "CensusItem") (EVar "rule")) (EApp (EVar "entryKey") (EVar "entry"))) (EVar "text"))))) (DoExpr (EIf (EBinOp "==" (EVar "ifaceMod") (ELit (LString ""))) (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "impl with unqualified interface: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "")))) (EIf (EApp (EApp (EApp (EApp (EVar "implOutside") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes")) (EVar "entry")) (EListLit) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C3"))) (EVar "label"))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C4"))) (EBinOp "++" (EBinOp "++" (ELit (LString "default-method instance: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "")))))))))))
(DTypeSig false "typeItems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CensusItem")))))))
(DFunDef false "typeItems" ((PVar "libs") (PVar "facts") (PVar "ctorTypes") (PVar "refs")) (EBlock (DoLet false false (PVar "hit") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "ctor")) (EVar "refs")) (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EVar "ty")))))) (EVar "ctorTypes"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "CensusItem") (ELit (LString "C5"))) (EVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EVar "ty")))) (ELit (LString ")")))))) (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "hit")))))))
(DTypeSig false "unique" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unique" ((PVar "xs")) (EApp (EVar "M.keys") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (ELit LUnit)))) (EVar "xs")))))
(DTypeSig false "clausesRefs" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clausesRefs" ((PVar "clauses")) (EApp (EApp (EVar "flatMap") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "pats")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "++" (EVar "acc") (EApp (EVar "nodeRefs") (EVar "e"))))) (EListLit)) (EVar "body"))))) (EVar "clauses")))
(DTypeSig false "patRefs" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patRefs" ((PCon "PCon" (PVar "name") (PVar "ps"))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "ps"))))
(DFunDef false "patRefs" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patRefs") (EVar "a")) (EApp (EVar "patRefs") (EVar "b"))))
(DFunDef false "patRefs" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "patRefs" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PRec" (PVar "name") (PVar "fields") PWild)) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "flatMap") (EVar "fieldRefs")) (EVar "fields"))))
(DFunDef false "patRefs" ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "patRefs" ((PCon "PVar" PWild PWild PWild)) (EListLit))
(DFunDef false "patRefs" ((PCon "PWild")) (EListLit))
(DFunDef false "patRefs" ((PCon "PLit" PWild)) (EListLit))
(DFunDef false "patRefs" ((PCon "PRng" PWild PWild PWild)) (EListLit))
(DTypeSig false "fieldRefs" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldRefs" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "fieldRefs" (PWild) (EListLit))
(DTypeSig false "routeRefs" (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "routeRefs" ((PCon "RKey" (PVar "word") (PVar "reqs") (PVar "sups"))) (EBinOp "::" (EVar "word") (EApp (EApp (EVar "flatMap") (EVar "routeRefs")) (EBinOp "++" (EVar "reqs") (EVar "sups")))))
(DFunDef false "routeRefs" ((PCon "RProj" (PVar "r") PWild)) (EApp (EVar "routeRefs") (EVar "r")))
(DFunDef false "routeRefs" (PWild) (EListLit))
(DTypeSig false "armRefs" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armRefs" ((PCon "CArm" (PVar "p") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patRefs") (EVar "p")) (EApp (EApp (EVar "flatMap") (EVar "guardRefs")) (EVar "guards"))))
(DFunDef false "armRefs" ((PCon "CArmAlt" (PVar "p") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patRefs") (EVar "p")) (EApp (EApp (EVar "flatMap") (EVar "guardRefs")) (EVar "guards"))))
(DTypeSig false "guardRefs" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardRefs" ((PCon "CGBind" (PVar "p") PWild)) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "guardRefs" (PWild) (EListLit))
(DTypeSig false "nodeRefs" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nodeRefs" ((PCon "CVar" (PVar "name") PWild)) (EListLit (EVar "name")))
(DFunDef false "nodeRefs" ((PCon "CLam" (PVar "pats") PWild)) (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "pats")))
(DFunDef false "nodeRefs" ((PCon "CLet" PWild (PVar "p") PWild PWild)) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "nodeRefs" ((PCon "CLetGroup" (PVar "binds") PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "pats")))) (EVar "clauses")))) (EVar "binds")))
(DFunDef false "nodeRefs" ((PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EVar "flatMap") (EVar "armRefs")) (EVar "arms")))
(DFunDef false "nodeRefs" ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "flatMap") (EVar "armRefs")) (EVar "arms")))
(DFunDef false "nodeRefs" ((PCon "CRecord" (PVar "name") PWild)) (EListLit (EVar "name")))
(DFunDef false "nodeRefs" ((PCon "CVariantUpdate" (PVar "name") PWild PWild)) (EListLit (EVar "name")))
(DFunDef false "nodeRefs" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "flatMap") (EVar "stmtRefs")) (EVar "stmts")))
(DFunDef false "nodeRefs" ((PCon "CMethod" PWild (PVar "ev"))) (EApp (EApp (EVar "flatMap") (EVar "routeRefs")) (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))))
(DFunDef false "nodeRefs" ((PCon "CDict" (PVar "name") (PVar "routes"))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "flatMap") (EVar "routeRefs")) (EVar "routes"))))
(DFunDef false "nodeRefs" (PWild) (EListLit))
(DTypeSig false "stmtRefs" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stmtRefs" ((PCon "CSLet" PWild (PVar "p") PWild)) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "stmtRefs" (PWild) (EListLit))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitFault" true) (mem "EmitState" false) (mem "reference" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "layoutFunction" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "RecPatField" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "entryIface" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "isModuleMain" false) (mem "leadingDictParams" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "CoreSymbolOrigins" true) (mem "SymbolOrigin" true))))
(DData Public "NativeSelection" () ((variant "NativeSelection" (ConNamed (field "name" (TyCon "String")) (field "owner" (TyCon "String")) (field "arity" (TyCon "Int"))))) ())
(DTypeSig true "partitionNativeBindings" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))))))
(DFunDef false "partitionNativeBindings" ((PVar "moduleName") (PVar "facts") (PVar "binds") (PVar "names")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (EApp (EVar "Ok") (ETuple (EVar "binds") (EListLit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectNames") (EVar "names")) (EMethodRef "empty"))) (ELam ((PVar "selected")) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "binds")) (EVar "selected")) (EVar "selected")) (EListLit)) (EListLit))))))) (lgb "selectNames" (clause ((PList) (PVar "selected")) (EApp (EVar "Ok") (EVar "selected"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "selected")) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native selection")))) (EApp (EApp (EVar "selectNames") (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "selected")))))) (lgb "go" (clause ((PList) PWild (PVar "remaining") (PVar "locals") (PVar "natives")) (EMatch (EApp (EVar "M.keys") (EVar "remaining")) (arm (PCons (PVar "name") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection is not a top-level binding"))))) (arm (PList) () (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "locals")) (EApp (EVar "reverse") (EVar "natives"))))))) (clause ((PCons (PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (PVar "rest")) (PVar "selected") (PVar "remaining") (PVar "locals") (PVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EVar "remaining")) (EBinOp "::" (EVar "bind") (EVar "locals"))) (EVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "remaining"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native binding")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "faults")) (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EMethodRef "display") (EVar "faults"))))) (EApp (EVar "layoutFunction") (EVar "clauses")))) (ELam ((PVar "frame")) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "captures"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection requires a closed binding")))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "isEntryPoint") (EVar "facts")) (EVar "name"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection cannot be a module's main")))) (EIf (EApp (EVar "takesDictionary") (EVar "clauses")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection cannot take a dictionary parameter")))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (DoLet false false (PVar "owner") (EIf (EBinOp "==" (EVar "origin") (ELit (LString ""))) (EVar "moduleName") (EVar "origin"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EVar "NativeSelection") (EVar "name")) (EVar "owner")) (EFieldAccess (EVar "frame") "argumentCount"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EApp (EApp (EVar "M.delete") (EVar "name")) (EVar "remaining"))) (EVar "locals")) (EBinOp "::" (EVar "native") (EVar "natives"))))))))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "reserveNativeReferences" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "List") (TyCon "NativeSelection")) (TyCon "Unit"))))
(DFunDef false "reserveNativeReferences" (PWild (PList)) (ELit LUnit))
(DFunDef false "reserveNativeReferences" ((PVar "state") (PCons (PVar "native") (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "native") "arity") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EVar "GlobalImport") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "globalValues")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "native") "name")) (EMethodRef "index")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EVar "NativeFunction") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")) (EFieldAccess (EVar "native") "arity")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "native") "name")) (ETuple (EMethodRef "index") (EFieldAccess (EVar "native") "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))))))) (DoExpr (EApp (EApp (EVar "reserveNativeReferences") (EVar "state")) (EVar "rest")))))
(DTypeSig true "nativeNamesOwnedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeNamesOwnedBy" ((PVar "libs") (PVar "facts") (PVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (EApp (EApp (EApp (EVar "acceptedShape") (EVar "facts")) (EVar "name")) (EVar "clauses"))) (EListLit (EVar "name")) (EListLit)))) (EVar "binds")))
(DTypeSig false "acceptedShape" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))))
(DFunDef false "acceptedShape" ((PVar "facts") (PVar "name") (PVar "clauses")) (EMatch (EApp (EVar "layoutFunction") (EVar "clauses")) (arm (PCon "Ok" (PVar "frame")) () (EBinOp "&&" (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "captures")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "isEntryPoint") (EVar "facts")) (EVar "name"))))) (EApp (EVar "not") (EApp (EVar "takesDictionary") (EVar "clauses"))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "isEntryPoint" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isEntryPoint" ((PVar "facts") (PVar "name")) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name"))))
(DTypeSig false "takesDictionary" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "takesDictionary" ((PVar "clauses")) (EApp (EApp (EDictApp "any") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))) (EVar "clauses")))
(DTypeSig false "isLibrary" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLibrary" ((PVar "libs") (PVar "mid")) (EBinOp "&&" (EBinOp "/=" (EVar "mid") (ELit (LString ""))) (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "libs"))))
(DData Public "CensusItem" () ((variant "CensusItem" (ConNamed (field "rule" (TyCon "String")) (field "key" (TyCon "String")) (field "label" (TyCon "String"))))) ())
(DTypeSig true "splitCensus" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "splitCensus" ((PVar "libs") (PVar "program")) (EBlock (DoLet false false (PVar "items") (EApp (EApp (EVar "censusItems") (EVar "libs")) (EVar "program"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "rule")) (EMatch (EApp (EApp (EDictApp "count") (ELam ((PVar "item")) (EBinOp "==" (EFieldAccess (EVar "item") "rule") (EVar "rule")))) (EVar "items")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (EVar "rule") (EVar "n"))))))) (EListLit (ELit (LString "C1")) (ELit (LString "C2")) (ELit (LString "C3")) (ELit (LString "C4")) (ELit (LString "C5")) (ELit (LString "C6")))))))
(DTypeSig true "censusItems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CensusItem")))))
(DFunDef false "censusItems" ((PVar "libs") (PAs "program" (PCon "CProgram" (PVar "binds") PWild (PVar "ctorTypes") (PVar "impls") PWild (PVar "facts")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "classifyBind") (EVar "libs")) (EVar "facts"))) (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "classifyImpl") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes"))) (EVar "impls"))) (EApp (EApp (EApp (EApp (EVar "typeItems") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes")) (EApp (EApp (EVar "outsideRefs") (EVar "libs")) (EVar "program")))))
(DTypeSig true "censusBlockers" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CensusItem")))))
(DFunDef false "censusBlockers" ((PVar "libs") (PVar "program")) (EBlock (DoLet false false (PVar "refs") (EApp (EApp (EVar "outsideRefs") (EVar "libs")) (EVar "program"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "item")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "item") "rule") (ELit (LString "C5"))) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "item") "key")) (EVar "refs"))))) (EApp (EApp (EVar "censusItems") (EVar "libs")) (EVar "program"))))))
(DTypeSig false "outsideRefs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "outsideRefs" ((PVar "libs") (PCon "CProgram" (PVar "binds") PWild (PVar "ctorTypes") (PVar "impls") PWild (PVar "facts"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PAs "bind" (PCon "CBind" PWild (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EApp (EVar "bindOutside") (EVar "libs")) (EVar "facts")) (EVar "bind")) (EApp (EVar "clausesRefs") (EVar "clauses")) (EListLit)))) (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EIf (EApp (EApp (EApp (EApp (EVar "implOutside") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes")) (EVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))) (EListLit)))) (EVar "impls"))))
(DTypeSig false "originOfName" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SymbolOrigin")))))
(DFunDef false "originOfName" ((PVar "facts") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "origins") "functions")))))
(DTypeSig false "generatedSource" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "generatedSource" (PWild (PLit (LString "lifted-local")) (PVar "name")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "S.split") (ELit (LString "$"))) (EVar "name"))) (arm (PCons (PLit (LString "lb")) (PCons PWild (PCons (PVar "mid") PWild))) () (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))
(DFunDef false "generatedSource" ((PVar "facts") (PLit (LString "dictionary-worker")) (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "S.stripPrefix") (ELit (LString "$specialize$"))) (EVar "name"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "S.indexOf") (ELit (LString ":"))) (EVar "rest"))) (ELam ((PVar "colon")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "S.toInt") (EApp (EApp (EVar "S.take") (EVar "colon")) (EVar "rest")))) (ELam ((PVar "width")) (EApp (EVar "Some") (EApp (EApp (EVar "originModule") (EVar "facts")) (EApp (EApp (EVar "S.take") (EVar "width")) (EApp (EApp (EVar "S.drop") (EBinOp "+" (EVar "colon") (ELit (LInt 1)))) (EVar "rest"))))))))))))
(DFunDef false "generatedSource" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "sourceModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceModule" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOfName") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "bindOutside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "bindOutside" ((PVar "libs") (PVar "facts") (PCon "CBind" (PVar "name") PWild PWild PWild)) (EMatch (EApp (EApp (EVar "sourceModule") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "classifyBind" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CensusItem"))))))
(DFunDef false "classifyBind" ((PVar "libs") (PVar "facts") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "item") (ELam ((PVar "rule") (PVar "label")) (EListLit (EApp (EApp (EApp (EVar "CensusItem") (EVar "rule")) (EVar "name")) (EVar "label"))))) (DoExpr (EMatch (EApp (EApp (EVar "originOfName") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid"))) (EListLit) (EMatch (EApp (EVar "layoutFunction") (EVar "clauses")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "layout fault: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "frame")) () (EIf (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "item") (ELit (LString "C2"))) (EVar "name")) (EIf (EApp (EVar "takesDictionary") (EVar "clauses")) (EApp (EApp (EVar "item") (ELit (LString "C3"))) (EVar "name")) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "captures")) (EApp (EApp (EVar "item") (ELit (LString "C1"))) (EVar "name")) (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "capturing top-level: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))))))) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EMatch (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name")) (arm (PCon "Some" (PVar "mid")) () (EIf (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")) (EApp (EApp (EVar "item") (ELit (LString "C4"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EListLit))) (arm (PCon "None") () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unattributed ")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (arm (PCon "Some" (PCon "SingleOrigin" PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "single-origin binding: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Some" (PCon "BuiltinOrigin" (PVar "tag"))) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "builtin ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "binding with no origin: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))))
(DTypeSig false "implModules" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "implModules" ((PVar "facts") (PVar "ctorTypes") (PVar "entry")) (ETuple (EApp (EVar "ifaceModule") (EApp (EVar "entryIface") (EVar "entry"))) (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EApp (EVar "entryTag") (EVar "entry")))))
(DTypeSig false "entryTag" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" (PVar "tag") PWild PWild PWild PWild PWild PWild))) (EVar "tag"))
(DFunDef false "entryTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild (PVar "tag") PWild PWild PWild PWild PWild))) (EVar "tag"))
(DTypeSig false "ifaceModule" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ifaceModule" ((PVar "word")) (EMatch (EApp (EApp (EVar "S.indexOf") (ELit (LString "::"))) (EVar "word")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "S.take") (EVar "i")) (EVar "word"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "typeModule" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "typeModule" ((PVar "facts") (PVar "ctorTypes") (PVar "tag")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple PWild (PVar "ty"))) (EBinOp "==" (EVar "ty") (EVar "tag")))) (EVar "ctorTypes")) (arm (PCon "Some" (PTuple (PVar "ctor") PWild)) () (EApp (EApp (EVar "optionOr") (ELit (LString "core"))) (EApp (EApp (EApp (EVar "constructorModule") (EVar "facts")) (EVar "tag")) (EVar "ctor")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "S.lastIndexOf") (ELit (LString "."))) (EVar "tag")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "S.take") (EVar "i")) (EVar "tag"))) (arm (PCon "None") () (ELit (LString "core")))))))
(DTypeSig false "constructorModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constructorModule" ((PVar "facts") (PVar "ty") (PVar "ctor")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EVar "origins") "constructors"))) (ELam ((PVar "rows")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ctor")) (EVar "rows")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "implOutside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyCon "Bool"))))))
(DFunDef false "implOutside" ((PVar "libs") (PVar "facts") (PVar "ctorTypes") (PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "ifaceMod") (PVar "typeMod")) (EApp (EApp (EApp (EVar "implModules") (EVar "facts")) (EVar "ctorTypes")) (EVar "entry"))) (DoExpr (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "ifaceMod")) (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "typeMod")))))))
(DTypeSig false "classifyImpl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "CensusItem")))))))
(DFunDef false "classifyImpl" ((PVar "libs") (PVar "facts") (PVar "ctorTypes") (PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "ifaceMod") PWild) (EApp (EApp (EApp (EVar "implModules") (EVar "facts")) (EVar "ctorTypes")) (EVar "entry"))) (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString " @ "))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString "")))) (DoLet false false (PVar "item") (ELam ((PVar "rule") (PVar "text")) (EListLit (EApp (EApp (EApp (EVar "CensusItem") (EVar "rule")) (EApp (EVar "entryKey") (EVar "entry"))) (EVar "text"))))) (DoExpr (EIf (EBinOp "==" (EVar "ifaceMod") (ELit (LString ""))) (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "impl with unqualified interface: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "")))) (EIf (EApp (EApp (EApp (EApp (EVar "implOutside") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes")) (EVar "entry")) (EListLit) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C3"))) (EVar "label"))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C4"))) (EBinOp "++" (EBinOp "++" (ELit (LString "default-method instance: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "")))))))))))
(DTypeSig false "typeItems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CensusItem")))))))
(DFunDef false "typeItems" ((PVar "libs") (PVar "facts") (PVar "ctorTypes") (PVar "refs")) (EBlock (DoLet false false (PVar "hit") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "ctor")) (EVar "refs")) (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EVar "ty")))))) (EVar "ctorTypes"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "CensusItem") (ELit (LString "C5"))) (EVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EVar "ty")))) (ELit (LString ")")))))) (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "hit")))))))
(DTypeSig false "unique" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unique" ((PVar "xs")) (EApp (EVar "M.keys") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (ELit LUnit)))) (EVar "xs")))))
(DTypeSig false "clausesRefs" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clausesRefs" ((PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "pats")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "++" (EVar "acc") (EApp (EVar "nodeRefs") (EVar "e"))))) (EListLit)) (EVar "body"))))) (EVar "clauses")))
(DTypeSig false "patRefs" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patRefs" ((PCon "PCon" (PVar "name") (PVar "ps"))) (EBinOp "::" (EVar "name") (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "ps"))))
(DFunDef false "patRefs" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patRefs") (EVar "a")) (EApp (EVar "patRefs") (EVar "b"))))
(DFunDef false "patRefs" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "patRefs" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PRec" (PVar "name") (PVar "fields") PWild)) (EBinOp "::" (EVar "name") (EApp (EApp (EDictApp "flatMap") (EVar "fieldRefs")) (EVar "fields"))))
(DFunDef false "patRefs" ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "patRefs" ((PCon "PVar" PWild PWild PWild)) (EListLit))
(DFunDef false "patRefs" ((PCon "PWild")) (EListLit))
(DFunDef false "patRefs" ((PCon "PLit" PWild)) (EListLit))
(DFunDef false "patRefs" ((PCon "PRng" PWild PWild PWild)) (EListLit))
(DTypeSig false "fieldRefs" (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldRefs" ((PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "fieldRefs" (PWild) (EListLit))
(DTypeSig false "routeRefs" (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "routeRefs" ((PCon "RKey" (PVar "word") (PVar "reqs") (PVar "sups"))) (EBinOp "::" (EVar "word") (EApp (EApp (EDictApp "flatMap") (EVar "routeRefs")) (EBinOp "++" (EVar "reqs") (EVar "sups")))))
(DFunDef false "routeRefs" ((PCon "RProj" (PVar "r") PWild)) (EApp (EVar "routeRefs") (EVar "r")))
(DFunDef false "routeRefs" (PWild) (EListLit))
(DTypeSig false "armRefs" (TyFun (TyCon "CArm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "armRefs" ((PCon "CArm" (PVar "p") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patRefs") (EVar "p")) (EApp (EApp (EDictApp "flatMap") (EVar "guardRefs")) (EVar "guards"))))
(DFunDef false "armRefs" ((PCon "CArmAlt" (PVar "p") (PVar "guards") PWild)) (EBinOp "++" (EApp (EVar "patRefs") (EVar "p")) (EApp (EApp (EDictApp "flatMap") (EVar "guardRefs")) (EVar "guards"))))
(DTypeSig false "guardRefs" (TyFun (TyCon "CGuard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "guardRefs" ((PCon "CGBind" (PVar "p") PWild)) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "guardRefs" (PWild) (EListLit))
(DTypeSig false "nodeRefs" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nodeRefs" ((PCon "CVar" (PVar "name") PWild)) (EListLit (EVar "name")))
(DFunDef false "nodeRefs" ((PCon "CLam" (PVar "pats") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "pats")))
(DFunDef false "nodeRefs" ((PCon "CLet" PWild (PVar "p") PWild PWild)) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "nodeRefs" ((PCon "CLetGroup" (PVar "binds") PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "pats")))) (EVar "clauses")))) (EVar "binds")))
(DFunDef false "nodeRefs" ((PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EDictApp "flatMap") (EVar "armRefs")) (EVar "arms")))
(DFunDef false "nodeRefs" ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "armRefs")) (EVar "arms")))
(DFunDef false "nodeRefs" ((PCon "CRecord" (PVar "name") PWild)) (EListLit (EVar "name")))
(DFunDef false "nodeRefs" ((PCon "CVariantUpdate" (PVar "name") PWild PWild)) (EListLit (EVar "name")))
(DFunDef false "nodeRefs" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "flatMap") (EVar "stmtRefs")) (EVar "stmts")))
(DFunDef false "nodeRefs" ((PCon "CMethod" PWild (PVar "ev"))) (EApp (EApp (EDictApp "flatMap") (EVar "routeRefs")) (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))))
(DFunDef false "nodeRefs" ((PCon "CDict" (PVar "name") (PVar "routes"))) (EBinOp "::" (EVar "name") (EApp (EApp (EDictApp "flatMap") (EVar "routeRefs")) (EVar "routes"))))
(DFunDef false "nodeRefs" (PWild) (EListLit))
(DTypeSig false "stmtRefs" (TyFun (TyCon "CStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stmtRefs" ((PCon "CSLet" PWild (PVar "p") PWild)) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "stmtRefs" (PWild) (EListLit))
