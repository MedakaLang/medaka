# META
source_lines=632
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{EmitFault(..), EmitState, reference}
import backend.bc_frames.{layoutFunction}
import backend.bc_object.{Reference(..)}
import backend.package_plan.{bindingKind, PackageBindingKind(..)}
import frontend.ast.{
  Addr(..),
  Lit(..),
  Pat(..),
  RecPatField(..),
  Route(..),
  noDeclLoc,
}
import ir.core_ir.{
  CArm(..), CBind(..), CClause(..), CExpr(..), CGuard(..), CImplBody(..),
  CImplEntry(..), CProgram(..), CStmt(..), CallMode(..), CallSite(..),
  DeclFacts, MethodEvidence(..), entryKey, entryMethod, entryParts, implOwner,
  isModuleMain, originModule, originOf, LinkedRows(..), LinkedBinding(..)
}
import ir.core_walk.{foldExpr}
import map as M
import set as Elems
import list.{reverse, partition}
import string as S
import char as Char
import int as Int
import support.ordmap.{omLookup}
import types.extern_source.{runtimeExternSymbol}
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
        selectNames rest (M.insert name () selected)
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
          (layoutFunction noDeclLoc clauses)
        if not (isEmpty frame.captures) then
          Err (EmitFault name "native selection requires a closed binding")
        else if frame.argumentCount == 0 && isEntryPoint facts name then
          Err (EmitFault name "native selection cannot be a module's main")
        else
          let origin = originModule facts name
          let owner = if origin == "" then moduleName else origin
          let native = NativeSelection name owner frame.argumentCount
          go rest selected (M.delete name remaining) locals (native :: natives)

-- The native references a program that links [rows] reserves: each linked
-- function or value its bindings or impl entries name, unless a binding of the
-- program's own has that name.
export
linkedNativeSelections : LinkedRows -> CProgram -> List NativeSelection
linkedNativeSelections rows program =
  selectNamedNatives rows (foreignNameSet program)

export
selectNamedNatives : LinkedRows -> Elems.Set String -> List NativeSelection
selectNamedNatives rows named =
  flatMap
    ((row : LinkedBinding) =>
      if Elems.has row.lbName named then
        [NativeSelection row.lbName row.lbOwner row.lbArity]
      else
        [])
    rows.linkedBindings

-- Each name the program's bindings or impl entries mention that none of its
-- own bindings has, once: the functions, values, constructors and instance
-- keys it takes from outside, and its locals.
export
foreignNames : CProgram -> List String
foreignNames program = toList (foreignNameSet program)

export
foreignNameSet : CProgram -> Elems.Set String
foreignNameSet (CProgram binds _ _ impls _ _) =
  let own = Elems.fromList (map ((CBind name _ _ _) => name) binds)
  let named =
    Elems.fromList
      (flatMap ((CBind _ clauses _ _) => clausesRefs clauses) binds
        ++ flatMap
          (entry =>
            let (pats, body) = entryParts entry
            clausesRefs [CClause pats body])
          impls)
  Elems.difference named own

-- What the object keeps of [program] once the library bodies that never run in
-- bytecode are dropped: each binding of [linked] (called through the package's
-- row, so never executed) keeps its name and parameters and returns a literal,
-- and each binding of [dead] aborts naming itself, because a `Kept` or
-- `Synthesized` library body the dead analysis does not walk may still call it.
-- Nothing the dropped bodies mentioned is counted against the object (its extern
-- references, in particular).
export
retainedProgram : List String -> List String -> CProgram -> CProgram
retainedProgram linked dead (CProgram binds a b impls c facts) =
  let linkedNames = Elems.fromList linked
  let deadNames = Elems.fromList dead
  let stubFor =
    name =>
      if Elems.has name deadNames then
        Some (droppedTrap name)
      else if Elems.has name linkedNames then
        Some (_ => CLit (LInt 0))
      else
        None
  let stub =
    (bind@(CBind name clauses loc binder)) => match stubFor name
      Some body =>
        CBind
          name
          (map ((CClause pats _) => CClause pats (body pats)) clauses)
          loc
          binder
      None => bind
  CProgram (map stub binds) a b impls c facts

-- The body of a dead binding's stub: the runtime's `panic`, naming the binding
-- it replaces. A call in a clause with parameters is in tail position, which
-- `core_validate` checks against the flag.
droppedTrap : String -> List Pat -> CExpr
droppedTrap name pats =
  CApp
    (CVar (runtimeExternSymbol "panic") AGlobal)
    [
      CLit
        (LString
          "library binding \{name} was dropped from the bytecode and reached"),
    ]
    (CallSite CallDynamic (not (isEmpty pats)) noDeclLoc)

-- A selection of arity 0 is a global value the native half initialises: bytecode
-- reads its cell through a `GlobalImport` and never builds a copy of it.
export
reserveNativeReferences : EmitState -> List NativeSelection -> Unit
reserveNativeReferences _ [] = ()
reserveNativeReferences state (native :: rest) =
  if native.arity == 0 then
    let index = reference state (GlobalImport native.owner native.name)
    state.globalValues := M.insert native.name index !state.globalValues
  else
    let index =
      reference state (NativeFunction native.owner native.name native.arity)
    state.globals := M.insert native.name (index, native.arity) !state.globals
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

-- What a program does with the library bindings its Core holds, against a
-- package that exports some rows. [natives] are linked by reference; [refused]
-- names each library binding the package lacks that code left in bytecode
-- calls; [deadNames] names the library bindings nothing retained calls and the
-- package lacks; [held] counts the library bindings that stay in bytecode.
public export data LibraryLinks = LibraryLinks {
  natives : List String,
  refused : List String,
  deadNames : List String,
  held : HeldInBytecode,
}

-- The library bindings that stay in bytecode, by class: a compiler-made
-- wrapper whose local name no source can spell, specialised copies and lifted
-- locals of library functions, a library function nothing retained calls, and
-- a library function the package has but this program cannot link by
-- reference.
public export data HeldInBytecode = HeldInBytecode {
  synthesized : Int,
  specialised : Int,
  lifted : Int,
  dead : Int,
  kept : Int,
}

data LinkVerdict =
  | Linked String
  | Refused String
  | Synthesized
  | Specialised
  | Lifted
  | Dead String
  | Kept
  deriving (Eq)

-- [missing] answers the package's side: the messages for one wanted row
-- (owner, name, physical arity), empty when the package exports it so.
export
classifyLibraryBindings : List String ->
  ((String, String, Int) -> List String) ->
  CProgram ->
  LibraryLinks
classifyLibraryBindings libs missing (program@(CProgram binds _ _ _ _ facts)) =
  let referrers =
    fold
      (acc (referrer, ref) =>
        if M.has ref acc then acc else M.insert ref referrer acc)
      empty
      (retainedRefPairs libs program)
  let verdicts =
    flatMap (bind => libraryVerdict libs missing facts referrers bind) binds
  let (natives, refused) = linkedAndRefused verdicts
  LibraryLinks {
    natives = natives,
    refused = refused,
    deadNames = flatMap deadName verdicts,
    held = HeldInBytecode {
      synthesized = count (== Synthesized) verdicts,
      specialised = count (== Specialised) verdicts,
      lifted = count (== Lifted) verdicts,
      dead = count isDead verdicts,
      kept = count (== Kept) verdicts,
    },
  }

deadName : LinkVerdict -> List String
deadName (Dead name) = [name]
deadName _ = []

isDead : LinkVerdict -> Bool
isDead (Dead _) = True
isDead _ = False

-- The names linked by reference and the messages of the refused bindings.
linkedAndRefused : List LinkVerdict -> (List String, List String)
linkedAndRefused [] = ([], [])
linkedAndRefused (verdict :: rest) =
  let (linked, refused) = linkedAndRefused rest
  match verdict
    Linked name => (name :: linked, refused)
    Refused message => (linked, message :: refused)
    _ => (linked, refused)

libraryVerdict : List String ->
  ((String, String, Int) -> List String) ->
  DeclFacts ->
  M.Map String String ->
  CBind ->
  List LinkVerdict
libraryVerdict libs missing facts referrers (CBind name clauses _ _) =
  match originOf facts name
    Some (ModuleOrigin mid source) =>
      if not (isLibrary libs mid) then
        []
      else match bindingKind name clauses
        Err faults =>
          if startsWithDigit source then
            [Synthesized]
          else
            [Refused (S.join "; " faults)]
        Ok kind =>
          let defects = missing (mid, source, rowArity kind)
          if isEmpty defects then
            [if acceptedShape facts name clauses then Linked name else Kept]
          else if startsWithDigit source then
            [Synthesized]
          else match M.get name referrers
            Some referrer =>
              [Refused "\{S.join "; " defects}, referenced by \{referrer}"]
            None => [Dead name]
    Some (GeneratedOrigin _ _) => match libraryCopy libs facts name
      Some "dictionary-worker" => [Specialised]
      Some "static-argument-worker" => [Specialised]
      Some _ => [Lifted]
      None => []
    _ => []

-- The arity a package row records for a binding of this kind.
rowArity : PackageBindingKind -> Int
rowArity (PackageFunction arity) = arity
rowArity PackageGlobal = 0

-- The family of a copy of a library binding that stays in bytecode, a
-- `dictionary-worker`, a `static-argument-worker` or a `lifted-local`.
libraryCopy : List String -> DeclFacts -> String -> Option String
libraryCopy libs facts name = match originOf facts name
  Some (GeneratedOrigin family _) => do
    mid <- generatedSource facts family name
    if isLibrary libs mid
      && elem family [
        "dictionary-worker", "static-argument-worker", "lifted-local"
      ] then
      Some family
    else
      None
  _ => None

-- Whether [name] begins with a digit, as only a binding the compiler made
-- (a driver pin, a synthesized wrapper) can.
export
startsWithDigit : String -> Bool
startsWithDigit name =
  let chars = S.toChars name
  arrayLength chars > 0 && Char.isDigit (arrayGetUnsafe 0 chars)

-- The types of [libs] that constructors in the program's Core belong to.
export
libraryTypeNames : List String -> CProgram -> List String
libraryTypeNames libs (CProgram _ _ ctorTypes _ _ facts) =
  toList
    (Elems.fromList
      (flatMap
        ((ctor, ty) =>
          if isLibrary libs (optionOr "" (constructorModule facts ty ctor)) then
            [ty]
          else
            [])
        ctorTypes))

acceptedShape : DeclFacts -> String -> List CClause -> Bool
acceptedShape facts name clauses = match layoutFunction noDeclLoc clauses
  Ok frame =>
    isEmpty frame.captures
      && not (frame.argumentCount == 0 && isEntryPoint facts name)
  Err _ => False

isEntryPoint : DeclFacts -> String -> Bool
isEntryPoint facts name = name == "main" || isModuleMain facts name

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
    ++ flatMap (classifyImpl libs facts) impls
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

-- Each name code that stays in bytecode mentions, with the binding or instance
-- key that mentions it: code outside L, and the copies of library bindings that
-- such code reaches, transitively. A copy nothing retained reaches is dead.
retainedRefPairs : List String -> CProgram -> List (String, String)
retainedRefPairs libs (program@(CProgram binds _ _ _ _ facts)) =
  let copies =
    flatMap
      ((CBind name clauses _ _) =>
        if isSome (libraryCopy libs facts name) then
          [(name, clausesRefs clauses)]
        else
          [])
      binds
  reachCopies (outsideRefPairs libs program) copies

-- [pairs] and, below them, the references of each pending copy a name in
-- [pairs] mentions, and so on until no further copy is mentioned.
reachCopies : List (String, String) ->
  List (String, List String) ->
  List (String, String)
reachCopies pairs pending =
  let reached = Elems.fromList (map snd pairs)
  let (hit, rest) = partition ((name, _) => Elems.has name reached) pending
  pairs
    ++ (if isEmpty hit then
      []
    else
      reachCopies
        (flatMap ((name, refs) => map (ref => (name, ref)) refs) hit)
        rest)

-- Every name code outside L mentions: bindings, instance keys and constructors.
outsideRefs : List String -> CProgram -> List String
outsideRefs libs program = map snd (outsideRefPairs libs program)

-- Each name code outside L mentions with the binding or instance key that
-- mentions it.
outsideRefPairs : List String -> CProgram -> List (String, String)
outsideRefPairs libs (CProgram binds _ _ impls _ facts) =
  flatMap
      ((bind@(CBind name clauses _ _)) =>
        if bindOutside libs facts bind then
          map (ref => (name, ref)) (clausesRefs clauses)
        else
          [])
      binds
    ++ flatMap
      (entry =>
        if implOutside libs facts entry then
          let (pats, body) = entryParts entry
          map (ref => (entryKey entry, ref)) (clausesRefs [CClause pats body])
        else
          [])
      impls

-- The module a generated binding was made from: a `lifted-local` name is
-- `<local>$<module>$<declaration>$<k>$lb` and a dictionary worker's is `$specialize$<len>:<name>..`;
-- a static-argument worker's origin names, after itself, the function it was
-- copied or floated out of.
generatedSource : DeclFacts -> String -> String -> Option String
generatedSource _ "lifted-local" name = match reverse (S.split "$" name)
  "lb" :: _ :: _ :: mid :: _ => Some mid
  _ => None
generatedSource facts "dictionary-worker" name = do
  rest <- S.stripPrefix "$specialize$" name
  colon <- S.indexOf ":" rest
  width <- Int.parse (S.take colon rest)
  Some (originModule facts (S.take width (S.drop (colon + 1) rest)))
generatedSource facts "static-argument-worker" name = match originOf facts name
  Some (GeneratedOrigin _ (_ :: source :: _)) =>
    Some (originModule facts source)
  _ => None
generatedSource _ _ _ = None

-- A binding's owning module, or the module a generated binding came from.
sourceModule : DeclFacts -> String -> Option String
sourceModule facts name = match originOf facts name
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
  match originOf facts name
    Some (ModuleOrigin mid _) =>
      if not (isLibrary libs mid) then
        []
      else match layoutFunction noDeclLoc clauses
        Err _ => item "C6" "layout fault: \{name}"
        Ok frame =>
          if frame.argumentCount == 0 then
            item "C2" name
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

-- An impl is outside L when the module that declares it is, and an impl Core
-- records no owner for counts as outside.
implOutside : List String -> DeclFacts -> CImplEntry -> Bool
implOutside libs facts entry = match implOwner facts (entryKey entry)
  Some mid => not (isLibrary libs mid)
  None => True

classifyImpl : List String -> DeclFacts -> CImplEntry -> List CensusItem
classifyImpl libs facts entry =
  let label = "\{entryMethod entry} @ \{entryKey entry}"
  let item = rule text => [CensusItem rule (entryKey entry) text]
  if isNone (implOwner facts (entryKey entry)) then
    item "C6" "impl with no owner: \{label}"
  else if implOutside libs facts entry then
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
    (toList (Elems.fromList (map snd hit)))

-- ── references ───────────────────────────────────────────────────────────────

export
clausesRefs : List CClause -> List String
clausesRefs clauses =
  flatMap
    ((CClause pats body) =>
      let prependRefs =
        seen expr => fold (acc name => name :: acc) seen (nodeRefs expr)
      flatMap patRefs pats ++ reverse (foldExpr prependRefs [] body))
    clauses

patRefs : Pat -> List String
patRefs (PCon name _ ps) = name :: flatMap patRefs ps
patRefs (PCons a b) = patRefs a ++ patRefs b
patRefs (PTuple ps) = flatMap patRefs ps
patRefs (PList ps) = flatMap patRefs ps
patRefs (PAs _ _ _ p) = patRefs p
patRefs (POr ps) = flatMap patRefs ps
patRefs (PRec name _ fields _) = name :: flatMap fieldRefs fields
patRefs (PAnn p _ | PLoc _ p) = patRefs p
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
(DUse false (UseGroup ("backend" "package_plan") ((mem "bindingKind" false) (mem "PackageBindingKind" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Route" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CallMode" true) (mem "CallSite" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "implOwner" false) (mem "isModuleMain" false) (mem "originModule" false) (mem "originOf" false) (mem "LinkedRows" true) (mem "LinkedBinding" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "Elems"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "partition" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "CoreSymbolOrigins" true) (mem "SymbolOrigin" true))))
(DData Public "NativeSelection" () ((variant "NativeSelection" (ConNamed (field "name" (TyCon "String")) (field "owner" (TyCon "String")) (field "arity" (TyCon "Int"))))) ())
(DTypeSig true "partitionNativeBindings" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))))))
(DFunDef false "partitionNativeBindings" ((PVar "moduleName") (PVar "facts") (PVar "binds") (PVar "names")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EIf (EApp (EVar "isEmpty") (EVar "names")) (EApp (EVar "Ok") (ETuple (EVar "binds") (EListLit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectNames") (EVar "names")) (EVar "empty"))) (ELam ((PVar "selected")) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "binds")) (EVar "selected")) (EVar "selected")) (EListLit)) (EListLit))))))) (lgb "selectNames" (clause ((PList) (PVar "selected")) (EApp (EVar "Ok") (EVar "selected"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "selected")) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native selection")))) (EApp (EApp (EVar "selectNames") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "selected")))))) (lgb "go" (clause ((PList) PWild (PVar "remaining") (PVar "locals") (PVar "natives")) (EMatch (EApp (EVar "M.keys") (EVar "remaining")) (arm (PCons (PVar "name") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection is not a top-level binding"))))) (arm (PList) () (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "locals")) (EApp (EVar "reverse") (EVar "natives"))))))) (clause ((PCons (PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (PVar "rest")) (PVar "selected") (PVar "remaining") (PVar "locals") (PVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EVar "remaining")) (EBinOp "::" (EVar "bind") (EVar "locals"))) (EVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "remaining"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native binding")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "faults")) (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EVar "display") (EVar "faults"))))) (EApp (EApp (EVar "layoutFunction") (EVar "noDeclLoc")) (EVar "clauses")))) (ELam ((PVar "frame")) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "captures"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection requires a closed binding")))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "isEntryPoint") (EVar "facts")) (EVar "name"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection cannot be a module's main")))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (DoLet false false (PVar "owner") (EIf (EBinOp "==" (EVar "origin") (ELit (LString ""))) (EVar "moduleName") (EVar "origin"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EVar "NativeSelection") (EVar "name")) (EVar "owner")) (EFieldAccess (EVar "frame") "argumentCount"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EApp (EApp (EVar "M.delete") (EVar "name")) (EVar "remaining"))) (EVar "locals")) (EBinOp "::" (EVar "native") (EVar "natives")))))))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "linkedNativeSelections" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "NativeSelection")))))
(DFunDef false "linkedNativeSelections" ((PVar "rows") (PVar "program")) (EApp (EApp (EVar "selectNamedNatives") (EVar "rows")) (EApp (EVar "foreignNameSet") (EVar "program"))))
(DTypeSig true "selectNamedNatives" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "Elems.Set") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))
(DFunDef false "selectNamedNatives" ((PVar "rows") (PVar "named")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EIf (EApp (EApp (EVar "Elems.has") (EFieldAccess (EVar "row") "lbName")) (EVar "named")) (EListLit (EApp (EApp (EApp (EVar "NativeSelection") (EFieldAccess (EVar "row") "lbName")) (EFieldAccess (EVar "row") "lbOwner")) (EFieldAccess (EVar "row") "lbArity"))) (EListLit))))) (EFieldAccess (EVar "rows") "linkedBindings")))
(DTypeSig true "foreignNames" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "foreignNames" ((PVar "program")) (EApp (EVar "toList") (EApp (EVar "foreignNameSet") (EVar "program"))))
(DTypeSig true "foreignNameSet" (TyFun (TyCon "CProgram") (TyApp (TyCon "Elems.Set") (TyCon "String"))))
(DFunDef false "foreignNameSet" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoLet false false (PVar "own") (EApp (EVar "Elems.fromList") (EApp (EApp (EVar "map") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))) (EVar "binds")))) (DoLet false false (PVar "named") (EApp (EVar "Elems.fromList") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EVar "clausesRefs") (EVar "clauses")))) (EVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))))) (EVar "impls"))))) (DoExpr (EApp (EApp (EVar "Elems.difference") (EVar "named")) (EVar "own")))))
(DTypeSig true "retainedProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "retainedProgram" ((PVar "linked") (PVar "dead") (PCon "CProgram" (PVar "binds") (PVar "a") (PVar "b") (PVar "impls") (PVar "c") (PVar "facts"))) (EBlock (DoLet false false (PVar "linkedNames") (EApp (EVar "Elems.fromList") (EVar "linked"))) (DoLet false false (PVar "deadNames") (EApp (EVar "Elems.fromList") (EVar "dead"))) (DoLet false false (PVar "stubFor") (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "Elems.has") (EVar "name")) (EVar "deadNames")) (EApp (EVar "Some") (EApp (EVar "droppedTrap") (EVar "name"))) (EIf (EApp (EApp (EVar "Elems.has") (EVar "name")) (EVar "linkedNames")) (EApp (EVar "Some") (ELam (PWild) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0)))))) (EVar "None"))))) (DoLet false false (PVar "stub") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "binder")))) (EMatch (EApp (EVar "stubFor") (EVar "name")) (arm (PCon "Some" (PVar "body")) () (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EVar "body") (EVar "pats"))))) (EVar "clauses"))) (EVar "loc")) (EVar "binder"))) (arm (PCon "None") () (EVar "bind"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EVar "stub")) (EVar "binds"))) (EVar "a")) (EVar "b")) (EVar "impls")) (EVar "c")) (EVar "facts")))))
(DTypeSig false "droppedTrap" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))
(DFunDef false "droppedTrap" ((PVar "name") (PVar "pats")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EApp (EVar "runtimeExternSymbol") (ELit (LString "panic")))) (EVar "AGlobal"))) (EListLit (EApp (EVar "CLit") (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString "library binding ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " was dropped from the bytecode and reached"))))))) (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "pats")))) (EVar "noDeclLoc"))))
(DTypeSig true "reserveNativeReferences" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "List") (TyCon "NativeSelection")) (TyCon "Unit"))))
(DFunDef false "reserveNativeReferences" (PWild (PList)) (ELit LUnit))
(DFunDef false "reserveNativeReferences" ((PVar "state") (PCons (PVar "native") (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "native") "arity") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EVar "GlobalImport") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globalValues")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "native") "name")) (EVar "index")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EVar "NativeFunction") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")) (EFieldAccess (EVar "native") "arity")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "native") "name")) (ETuple (EVar "index") (EFieldAccess (EVar "native") "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))))))) (DoExpr (EApp (EApp (EVar "reserveNativeReferences") (EVar "state")) (EVar "rest")))))
(DTypeSig true "nativeNamesOwnedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeNamesOwnedBy" ((PVar "libs") (PVar "facts") (PVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (EApp (EApp (EApp (EVar "acceptedShape") (EVar "facts")) (EVar "name")) (EVar "clauses"))) (EListLit (EVar "name")) (EListLit)))) (EVar "binds")))
(DData Public "LibraryLinks" () ((variant "LibraryLinks" (ConNamed (field "natives" (TyApp (TyCon "List") (TyCon "String"))) (field "refused" (TyApp (TyCon "List") (TyCon "String"))) (field "deadNames" (TyApp (TyCon "List") (TyCon "String"))) (field "held" (TyCon "HeldInBytecode"))))) ())
(DData Public "HeldInBytecode" () ((variant "HeldInBytecode" (ConNamed (field "synthesized" (TyCon "Int")) (field "specialised" (TyCon "Int")) (field "lifted" (TyCon "Int")) (field "dead" (TyCon "Int")) (field "kept" (TyCon "Int"))))) ())
(DData Private "LinkVerdict" () ((variant "Linked" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String"))) (variant "Synthesized" (ConPos)) (variant "Specialised" (ConPos)) (variant "Lifted" (ConPos)) (variant "Dead" (ConPos (TyCon "String"))) (variant "Kept" (ConPos))) ())
(DImpl true "Eq" ((TyCon "LinkVerdict")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Linked" (PVar "$der$a0")) (PCon "Linked" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Refused" (PVar "$der$a0")) (PCon "Refused" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Synthesized") (PCon "Synthesized")) () (EVar "True")) (arm (PTuple (PCon "Specialised") (PCon "Specialised")) () (EVar "True")) (arm (PTuple (PCon "Lifted") (PCon "Lifted")) () (EVar "True")) (arm (PTuple (PCon "Dead" (PVar "$der$a0")) (PCon "Dead" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Kept") (PCon "Kept")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "classifyLibraryBindings" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "LibraryLinks")))))
(DFunDef false "classifyLibraryBindings" ((PVar "libs") (PVar "missing") (PAs "program" (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "referrers") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "referrer") (PVar "ref"))) (EIf (EApp (EApp (EVar "M.has") (EVar "ref")) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "ref")) (EVar "referrer")) (EVar "acc"))))) (EVar "empty")) (EApp (EApp (EVar "retainedRefPairs") (EVar "libs")) (EVar "program")))) (DoLet false false (PVar "verdicts") (EApp (EApp (EVar "flatMap") (ELam ((PVar "bind")) (EApp (EApp (EApp (EApp (EApp (EVar "libraryVerdict") (EVar "libs")) (EVar "missing")) (EVar "facts")) (EVar "referrers")) (EVar "bind")))) (EVar "binds"))) (DoLet false false (PTuple (PVar "natives") (PVar "refused")) (EApp (EVar "linkedAndRefused") (EVar "verdicts"))) (DoExpr (ERecordCreate "LibraryLinks" ((fa "natives" (EVar "natives")) (fa "refused" (EVar "refused")) (fa "deadNames" (EApp (EApp (EVar "flatMap") (EVar "deadName")) (EVar "verdicts"))) (fa "held" (ERecordCreate "HeldInBytecode" ((fa "synthesized" (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Synthesized")))) (EVar "verdicts"))) (fa "specialised" (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Specialised")))) (EVar "verdicts"))) (fa "lifted" (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Lifted")))) (EVar "verdicts"))) (fa "dead" (EApp (EApp (EVar "count") (EVar "isDead")) (EVar "verdicts"))) (fa "kept" (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Kept")))) (EVar "verdicts")))))))))))
(DTypeSig false "deadName" (TyFun (TyCon "LinkVerdict") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "deadName" ((PCon "Dead" (PVar "name"))) (EListLit (EVar "name")))
(DFunDef false "deadName" (PWild) (EListLit))
(DTypeSig false "isDead" (TyFun (TyCon "LinkVerdict") (TyCon "Bool")))
(DFunDef false "isDead" ((PCon "Dead" PWild)) (EVar "True"))
(DFunDef false "isDead" (PWild) (EVar "False"))
(DTypeSig false "linkedAndRefused" (TyFun (TyApp (TyCon "List") (TyCon "LinkVerdict")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "linkedAndRefused" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "linkedAndRefused" ((PCons (PVar "verdict") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "linked") (PVar "refused")) (EApp (EVar "linkedAndRefused") (EVar "rest"))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "Linked" (PVar "name")) () (ETuple (EBinOp "::" (EVar "name") (EVar "linked")) (EVar "refused"))) (arm (PCon "Refused" (PVar "message")) () (ETuple (EVar "linked") (EBinOp "::" (EVar "message") (EVar "refused")))) (arm PWild () (ETuple (EVar "linked") (EVar "refused")))))))
(DTypeSig false "libraryVerdict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "LinkVerdict"))))))))
(DFunDef false "libraryVerdict" ((PVar "libs") (PVar "missing") (PVar "facts") (PVar "referrers") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") (PVar "source"))) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid"))) (EListLit) (EMatch (EApp (EApp (EVar "bindingKind") (EVar "name")) (EVar "clauses")) (arm (PCon "Err" (PVar "faults")) () (EIf (EApp (EVar "startsWithDigit") (EVar "source")) (EListLit (EVar "Synthesized")) (EListLit (EApp (EVar "Refused") (EApp (EApp (EVar "S.join") (ELit (LString "; "))) (EVar "faults")))))) (arm (PCon "Ok" (PVar "kind")) () (EBlock (DoLet false false (PVar "defects") (EApp (EVar "missing") (ETuple (EVar "mid") (EVar "source") (EApp (EVar "rowArity") (EVar "kind"))))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "defects")) (EListLit (EIf (EApp (EApp (EApp (EVar "acceptedShape") (EVar "facts")) (EVar "name")) (EVar "clauses")) (EApp (EVar "Linked") (EVar "name")) (EVar "Kept"))) (EIf (EApp (EVar "startsWithDigit") (EVar "source")) (EListLit (EVar "Synthesized")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "referrers")) (arm (PCon "Some" (PVar "referrer")) () (EListLit (EApp (EVar "Refused") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.join") (ELit (LString "; "))) (EVar "defects")))) (ELit (LString ", referenced by "))) (EApp (EVar "$core.display") (EVar "referrer"))) (ELit (LString "")))))) (arm (PCon "None") () (EListLit (EApp (EVar "Dead") (EVar "name"))))))))))))) (arm (PCon "Some" (PCon "GeneratedOrigin" PWild PWild)) () (EMatch (EApp (EApp (EApp (EVar "libraryCopy") (EVar "libs")) (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PLit (LString "dictionary-worker"))) () (EListLit (EVar "Specialised"))) (arm (PCon "Some" (PLit (LString "static-argument-worker"))) () (EListLit (EVar "Specialised"))) (arm (PCon "Some" PWild) () (EListLit (EVar "Lifted"))) (arm (PCon "None") () (EListLit)))) (arm PWild () (EListLit))))
(DTypeSig false "rowArity" (TyFun (TyCon "PackageBindingKind") (TyCon "Int")))
(DFunDef false "rowArity" ((PCon "PackageFunction" (PVar "arity"))) (EVar "arity"))
(DFunDef false "rowArity" ((PCon "PackageGlobal")) (ELit (LInt 0)))
(DTypeSig false "libraryCopy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "libraryCopy" ((PVar "libs") (PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name"))) (ELam ((PVar "mid")) (EIf (EBinOp "&&" (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")) (EApp (EApp (EVar "elem") (EVar "family")) (EListLit (ELit (LString "dictionary-worker")) (ELit (LString "static-argument-worker")) (ELit (LString "lifted-local"))))) (EApp (EVar "Some") (EVar "family")) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "startsWithDigit" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithDigit" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "S.toChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "Char.isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig true "libraryTypeNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "libraryTypeNames" ((PVar "libs") (PCon "CProgram" PWild PWild (PVar "ctorTypes") PWild PWild (PVar "facts"))) (EApp (EVar "toList") (EApp (EVar "Elems.fromList") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EIf (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "constructorModule") (EVar "facts")) (EVar "ty")) (EVar "ctor")))) (EListLit (EVar "ty")) (EListLit)))) (EVar "ctorTypes")))))
(DTypeSig false "acceptedShape" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))))
(DFunDef false "acceptedShape" ((PVar "facts") (PVar "name") (PVar "clauses")) (EMatch (EApp (EApp (EVar "layoutFunction") (EVar "noDeclLoc")) (EVar "clauses")) (arm (PCon "Ok" (PVar "frame")) () (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "captures")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "isEntryPoint") (EVar "facts")) (EVar "name")))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "isEntryPoint" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isEntryPoint" ((PVar "facts") (PVar "name")) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name"))))
(DTypeSig false "isLibrary" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLibrary" ((PVar "libs") (PVar "mid")) (EBinOp "&&" (EBinOp "/=" (EVar "mid") (ELit (LString ""))) (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "libs"))))
(DData Public "CensusItem" () ((variant "CensusItem" (ConNamed (field "rule" (TyCon "String")) (field "key" (TyCon "String")) (field "label" (TyCon "String"))))) ())
(DTypeSig true "splitCensus" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "splitCensus" ((PVar "libs") (PVar "program")) (EBlock (DoLet false false (PVar "items") (EApp (EApp (EVar "censusItems") (EVar "libs")) (EVar "program"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "rule")) (EMatch (EApp (EApp (EVar "count") (ELam ((PVar "item")) (EBinOp "==" (EFieldAccess (EVar "item") "rule") (EVar "rule")))) (EVar "items")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (EVar "rule") (EVar "n"))))))) (EListLit (ELit (LString "C1")) (ELit (LString "C2")) (ELit (LString "C3")) (ELit (LString "C4")) (ELit (LString "C5")) (ELit (LString "C6")))))))
(DTypeSig true "censusItems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CensusItem")))))
(DFunDef false "censusItems" ((PVar "libs") (PAs "program" (PCon "CProgram" (PVar "binds") PWild (PVar "ctorTypes") (PVar "impls") PWild (PVar "facts")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "classifyBind") (EVar "libs")) (EVar "facts"))) (EVar "binds")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "classifyImpl") (EVar "libs")) (EVar "facts"))) (EVar "impls"))) (EApp (EApp (EApp (EApp (EVar "typeItems") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes")) (EApp (EApp (EVar "outsideRefs") (EVar "libs")) (EVar "program")))))
(DTypeSig true "censusBlockers" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CensusItem")))))
(DFunDef false "censusBlockers" ((PVar "libs") (PVar "program")) (EBlock (DoLet false false (PVar "refs") (EApp (EApp (EVar "outsideRefs") (EVar "libs")) (EVar "program"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "item")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "item") "rule") (ELit (LString "C5"))) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "item") "key")) (EVar "refs"))))) (EApp (EApp (EVar "censusItems") (EVar "libs")) (EVar "program"))))))
(DTypeSig false "retainedRefPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "retainedRefPairs" ((PVar "libs") (PAs "program" (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "copies") (EApp (EApp (EVar "flatMap") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "libraryCopy") (EVar "libs")) (EVar "facts")) (EVar "name"))) (EListLit (ETuple (EVar "name") (EApp (EVar "clausesRefs") (EVar "clauses")))) (EListLit)))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "reachCopies") (EApp (EApp (EVar "outsideRefPairs") (EVar "libs")) (EVar "program"))) (EVar "copies")))))
(DTypeSig false "reachCopies" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "reachCopies" ((PVar "pairs") (PVar "pending")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "Elems.fromList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "pairs")))) (DoLet false false (PTuple (PVar "hit") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "Elems.has") (EVar "name")) (EVar "reached")))) (EVar "pending"))) (DoExpr (EBinOp "++" (EVar "pairs") (EIf (EApp (EVar "isEmpty") (EVar "hit")) (EListLit) (EApp (EApp (EVar "reachCopies") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "name") (PVar "refs"))) (EApp (EApp (EVar "map") (ELam ((PVar "ref")) (ETuple (EVar "name") (EVar "ref")))) (EVar "refs")))) (EVar "hit"))) (EVar "rest")))))))
(DTypeSig false "outsideRefs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "outsideRefs" ((PVar "libs") (PVar "program")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "outsideRefPairs") (EVar "libs")) (EVar "program"))))
(DTypeSig false "outsideRefPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "outsideRefPairs" ((PVar "libs") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EApp (EVar "bindOutside") (EVar "libs")) (EVar "facts")) (EVar "bind")) (EApp (EApp (EVar "map") (ELam ((PVar "ref")) (ETuple (EVar "name") (EVar "ref")))) (EApp (EVar "clausesRefs") (EVar "clauses"))) (EListLit)))) (EVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EIf (EApp (EApp (EApp (EVar "implOutside") (EVar "libs")) (EVar "facts")) (EVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "ref")) (ETuple (EApp (EVar "entryKey") (EVar "entry")) (EVar "ref")))) (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body"))))))) (EListLit)))) (EVar "impls"))))
(DTypeSig false "generatedSource" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "generatedSource" (PWild (PLit (LString "lifted-local")) (PVar "name")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "S.split") (ELit (LString "$"))) (EVar "name"))) (arm (PCons (PLit (LString "lb")) (PCons PWild (PCons PWild (PCons (PVar "mid") PWild)))) () (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))
(DFunDef false "generatedSource" ((PVar "facts") (PLit (LString "dictionary-worker")) (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "S.stripPrefix") (ELit (LString "$specialize$"))) (EVar "name"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "S.indexOf") (ELit (LString ":"))) (EVar "rest"))) (ELam ((PVar "colon")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EApp (EApp (EVar "S.take") (EVar "colon")) (EVar "rest")))) (ELam ((PVar "width")) (EApp (EVar "Some") (EApp (EApp (EVar "originModule") (EVar "facts")) (EApp (EApp (EVar "S.take") (EVar "width")) (EApp (EApp (EVar "S.drop") (EBinOp "+" (EVar "colon") (ELit (LInt 1)))) (EVar "rest"))))))))))))
(DFunDef false "generatedSource" ((PVar "facts") (PLit (LString "static-argument-worker")) (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "GeneratedOrigin" PWild (PCons PWild (PCons (PVar "source") PWild)))) () (EApp (EVar "Some") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "source")))) (arm PWild () (EVar "None"))))
(DFunDef false "generatedSource" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "sourceModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceModule" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "bindOutside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "bindOutside" ((PVar "libs") (PVar "facts") (PCon "CBind" (PVar "name") PWild PWild PWild)) (EMatch (EApp (EApp (EVar "sourceModule") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "classifyBind" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CensusItem"))))))
(DFunDef false "classifyBind" ((PVar "libs") (PVar "facts") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "item") (ELam ((PVar "rule") (PVar "label")) (EListLit (EApp (EApp (EApp (EVar "CensusItem") (EVar "rule")) (EVar "name")) (EVar "label"))))) (DoExpr (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid"))) (EListLit) (EMatch (EApp (EApp (EVar "layoutFunction") (EVar "noDeclLoc")) (EVar "clauses")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "layout fault: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "frame")) () (EIf (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "item") (ELit (LString "C2"))) (EVar "name")) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "captures")) (EApp (EApp (EVar "item") (ELit (LString "C1"))) (EVar "name")) (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "capturing top-level: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))))) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EMatch (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name")) (arm (PCon "Some" (PVar "mid")) () (EIf (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")) (EApp (EApp (EVar "item") (ELit (LString "C4"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EListLit))) (arm (PCon "None") () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unattributed ")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (arm (PCon "Some" (PCon "SingleOrigin" PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "single-origin binding: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Some" (PCon "BuiltinOrigin" (PVar "tag"))) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "builtin ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "binding with no origin: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))))
(DTypeSig false "typeModule" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "typeModule" ((PVar "facts") (PVar "ctorTypes") (PVar "tag")) (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple PWild (PVar "ty"))) (EBinOp "==" (EVar "ty") (EVar "tag")))) (EVar "ctorTypes")) (arm (PCon "Some" (PTuple (PVar "ctor") PWild)) () (EApp (EApp (EVar "optionOr") (ELit (LString "core"))) (EApp (EApp (EApp (EVar "constructorModule") (EVar "facts")) (EVar "tag")) (EVar "ctor")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "S.lastIndexOf") (ELit (LString "."))) (EVar "tag")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "S.take") (EVar "i")) (EVar "tag"))) (arm (PCon "None") () (ELit (LString "core")))))))
(DTypeSig false "constructorModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constructorModule" ((PVar "facts") (PVar "ty") (PVar "ctor")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EVar "origins") "constructors"))) (ELam ((PVar "rows")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ctor")) (EVar "rows")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "implOutside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CImplEntry") (TyCon "Bool")))))
(DFunDef false "implOutside" ((PVar "libs") (PVar "facts") (PVar "entry")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "entry"))) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "classifyImpl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "CensusItem"))))))
(DFunDef false "classifyImpl" ((PVar "libs") (PVar "facts") (PVar "entry")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString " @ "))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString "")))) (DoLet false false (PVar "item") (ELam ((PVar "rule") (PVar "text")) (EListLit (EApp (EApp (EApp (EVar "CensusItem") (EVar "rule")) (EApp (EVar "entryKey") (EVar "entry"))) (EVar "text"))))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "entry")))) (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "impl with no owner: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "")))) (EIf (EApp (EApp (EApp (EVar "implOutside") (EVar "libs")) (EVar "facts")) (EVar "entry")) (EListLit) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C3"))) (EVar "label"))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C4"))) (EBinOp "++" (EBinOp "++" (ELit (LString "default-method instance: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "")))))))))))
(DTypeSig false "typeItems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CensusItem")))))))
(DFunDef false "typeItems" ((PVar "libs") (PVar "facts") (PVar "ctorTypes") (PVar "refs")) (EBlock (DoLet false false (PVar "hit") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "ctor")) (EVar "refs")) (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EVar "ty")))))) (EVar "ctorTypes"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "CensusItem") (ELit (LString "C5"))) (EVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EVar "ty")))) (ELit (LString ")")))))) (EApp (EVar "toList") (EApp (EVar "Elems.fromList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "hit"))))))))
(DTypeSig true "clausesRefs" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clausesRefs" ((PVar "clauses")) (EApp (EApp (EVar "flatMap") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "prependRefs") (ELam ((PVar "seen") (PVar "expr")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "name")) (EBinOp "::" (EVar "name") (EVar "acc")))) (EVar "seen")) (EApp (EVar "nodeRefs") (EVar "expr"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "pats")) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "foldExpr") (EVar "prependRefs")) (EListLit)) (EVar "body")))))))) (EVar "clauses")))
(DTypeSig false "patRefs" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patRefs" ((PCon "PCon" (PVar "name") PWild (PVar "ps"))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "ps"))))
(DFunDef false "patRefs" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patRefs") (EVar "a")) (EApp (EVar "patRefs") (EVar "b"))))
(DFunDef false "patRefs" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "patRefs" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PRec" (PVar "name") PWild (PVar "fields") PWild)) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "flatMap") (EVar "fieldRefs")) (EVar "fields"))))
(DFunDef false "patRefs" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patRefs") (EVar "p")))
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
(DUse false (UseGroup ("backend" "package_plan") ((mem "bindingKind" false) (mem "PackageBindingKind" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Route" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CallMode" true) (mem "CallSite" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "implOwner" false) (mem "isModuleMain" false) (mem "originModule" false) (mem "originOf" false) (mem "LinkedRows" true) (mem "LinkedBinding" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "Elems"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "partition" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "CoreSymbolOrigins" true) (mem "SymbolOrigin" true))))
(DData Public "NativeSelection" () ((variant "NativeSelection" (ConNamed (field "name" (TyCon "String")) (field "owner" (TyCon "String")) (field "arity" (TyCon "Int"))))) ())
(DTypeSig true "partitionNativeBindings" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))))))
(DFunDef false "partitionNativeBindings" ((PVar "moduleName") (PVar "facts") (PVar "binds") (PVar "names")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (EApp (EVar "Ok") (ETuple (EVar "binds") (EListLit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectNames") (EVar "names")) (EMethodRef "empty"))) (ELam ((PVar "selected")) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "binds")) (EVar "selected")) (EVar "selected")) (EListLit)) (EListLit))))))) (lgb "selectNames" (clause ((PList) (PVar "selected")) (EApp (EVar "Ok") (EVar "selected"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "selected")) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native selection")))) (EApp (EApp (EVar "selectNames") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "selected")))))) (lgb "go" (clause ((PList) PWild (PVar "remaining") (PVar "locals") (PVar "natives")) (EMatch (EApp (EVar "M.keys") (EVar "remaining")) (arm (PCons (PVar "name") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection is not a top-level binding"))))) (arm (PList) () (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "locals")) (EApp (EVar "reverse") (EVar "natives"))))))) (clause ((PCons (PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (PVar "rest")) (PVar "selected") (PVar "remaining") (PVar "locals") (PVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EVar "remaining")) (EBinOp "::" (EVar "bind") (EVar "locals"))) (EVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "remaining"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native binding")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "faults")) (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EMethodRef "display") (EVar "faults"))))) (EApp (EApp (EVar "layoutFunction") (EVar "noDeclLoc")) (EVar "clauses")))) (ELam ((PVar "frame")) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "captures"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection requires a closed binding")))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "isEntryPoint") (EVar "facts")) (EVar "name"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection cannot be a module's main")))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (DoLet false false (PVar "owner") (EIf (EBinOp "==" (EVar "origin") (ELit (LString ""))) (EVar "moduleName") (EVar "origin"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EVar "NativeSelection") (EVar "name")) (EVar "owner")) (EFieldAccess (EVar "frame") "argumentCount"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EApp (EApp (EVar "M.delete") (EVar "name")) (EVar "remaining"))) (EVar "locals")) (EBinOp "::" (EVar "native") (EVar "natives")))))))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "linkedNativeSelections" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "NativeSelection")))))
(DFunDef false "linkedNativeSelections" ((PVar "rows") (PVar "program")) (EApp (EApp (EVar "selectNamedNatives") (EVar "rows")) (EApp (EVar "foreignNameSet") (EVar "program"))))
(DTypeSig true "selectNamedNatives" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "Elems.Set") (TyCon "String")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))
(DFunDef false "selectNamedNatives" ((PVar "rows") (PVar "named")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EIf (EApp (EApp (EVar "Elems.has") (EFieldAccess (EVar "row") "lbName")) (EVar "named")) (EListLit (EApp (EApp (EApp (EVar "NativeSelection") (EFieldAccess (EVar "row") "lbName")) (EFieldAccess (EVar "row") "lbOwner")) (EFieldAccess (EVar "row") "lbArity"))) (EListLit))))) (EFieldAccess (EVar "rows") "linkedBindings")))
(DTypeSig true "foreignNames" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "foreignNames" ((PVar "program")) (EApp (EMethodRef "toList") (EApp (EVar "foreignNameSet") (EVar "program"))))
(DTypeSig true "foreignNameSet" (TyFun (TyCon "CProgram") (TyApp (TyCon "Elems.Set") (TyCon "String"))))
(DFunDef false "foreignNameSet" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoLet false false (PVar "own") (EApp (EVar "Elems.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EVar "name"))) (EVar "binds")))) (DoLet false false (PVar "named") (EApp (EVar "Elems.fromList") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EVar "clausesRefs") (EVar "clauses")))) (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))))) (EVar "impls"))))) (DoExpr (EApp (EApp (EVar "Elems.difference") (EVar "named")) (EVar "own")))))
(DTypeSig true "retainedProgram" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "retainedProgram" ((PVar "linked") (PVar "dead") (PCon "CProgram" (PVar "binds") (PVar "a") (PVar "b") (PVar "impls") (PVar "c") (PVar "facts"))) (EBlock (DoLet false false (PVar "linkedNames") (EApp (EVar "Elems.fromList") (EVar "linked"))) (DoLet false false (PVar "deadNames") (EApp (EVar "Elems.fromList") (EVar "dead"))) (DoLet false false (PVar "stubFor") (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "Elems.has") (EVar "name")) (EVar "deadNames")) (EApp (EVar "Some") (EApp (EVar "droppedTrap") (EVar "name"))) (EIf (EApp (EApp (EVar "Elems.has") (EVar "name")) (EVar "linkedNames")) (EApp (EVar "Some") (ELam (PWild) (EApp (EVar "CLit") (EApp (EVar "LInt") (ELit (LInt 0)))))) (EVar "None"))))) (DoLet false false (PVar "stub") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "binder")))) (EMatch (EApp (EVar "stubFor") (EVar "name")) (arm (PCon "Some" (PVar "body")) () (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EVar "body") (EVar "pats"))))) (EVar "clauses"))) (EVar "loc")) (EVar "binder"))) (arm (PCon "None") () (EVar "bind"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EVar "stub")) (EVar "binds"))) (EVar "a")) (EVar "b")) (EVar "impls")) (EVar "c")) (EVar "facts")))))
(DTypeSig false "droppedTrap" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))
(DFunDef false "droppedTrap" ((PVar "name") (PVar "pats")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CVar") (EApp (EVar "runtimeExternSymbol") (ELit (LString "panic")))) (EVar "AGlobal"))) (EListLit (EApp (EVar "CLit") (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString "library binding ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " was dropped from the bytecode and reached"))))))) (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "pats")))) (EVar "noDeclLoc"))))
(DTypeSig true "reserveNativeReferences" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "List") (TyCon "NativeSelection")) (TyCon "Unit"))))
(DFunDef false "reserveNativeReferences" (PWild (PList)) (ELit LUnit))
(DFunDef false "reserveNativeReferences" ((PVar "state") (PCons (PVar "native") (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "native") "arity") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EVar "GlobalImport") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globalValues")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "native") "name")) (EMethodRef "index")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues")))))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EVar "NativeFunction") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")) (EFieldAccess (EVar "native") "arity")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "native") "name")) (ETuple (EMethodRef "index") (EFieldAccess (EVar "native") "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))))))) (DoExpr (EApp (EApp (EVar "reserveNativeReferences") (EVar "state")) (EVar "rest")))))
(DTypeSig true "nativeNamesOwnedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nativeNamesOwnedBy" ((PVar "libs") (PVar "facts") (PVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (EApp (EApp (EApp (EVar "acceptedShape") (EVar "facts")) (EVar "name")) (EVar "clauses"))) (EListLit (EVar "name")) (EListLit)))) (EVar "binds")))
(DData Public "LibraryLinks" () ((variant "LibraryLinks" (ConNamed (field "natives" (TyApp (TyCon "List") (TyCon "String"))) (field "refused" (TyApp (TyCon "List") (TyCon "String"))) (field "deadNames" (TyApp (TyCon "List") (TyCon "String"))) (field "held" (TyCon "HeldInBytecode"))))) ())
(DData Public "HeldInBytecode" () ((variant "HeldInBytecode" (ConNamed (field "synthesized" (TyCon "Int")) (field "specialised" (TyCon "Int")) (field "lifted" (TyCon "Int")) (field "dead" (TyCon "Int")) (field "kept" (TyCon "Int"))))) ())
(DData Private "LinkVerdict" () ((variant "Linked" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String"))) (variant "Synthesized" (ConPos)) (variant "Specialised" (ConPos)) (variant "Lifted" (ConPos)) (variant "Dead" (ConPos (TyCon "String"))) (variant "Kept" (ConPos))) ())
(DImpl true "Eq" ((TyCon "LinkVerdict")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Linked" (PVar "$der$a0")) (PCon "Linked" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Refused" (PVar "$der$a0")) (PCon "Refused" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Synthesized") (PCon "Synthesized")) () (EVar "True")) (arm (PTuple (PCon "Specialised") (PCon "Specialised")) () (EVar "True")) (arm (PTuple (PCon "Lifted") (PCon "Lifted")) () (EVar "True")) (arm (PTuple (PCon "Dead" (PVar "$der$a0")) (PCon "Dead" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Kept") (PCon "Kept")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "classifyLibraryBindings" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "LibraryLinks")))))
(DFunDef false "classifyLibraryBindings" ((PVar "libs") (PVar "missing") (PAs "program" (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "referrers") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "referrer") (PVar "ref"))) (EIf (EApp (EApp (EVar "M.has") (EVar "ref")) (EVar "acc")) (EVar "acc") (EApp (EApp (EApp (EVar "M.insert") (EVar "ref")) (EVar "referrer")) (EVar "acc"))))) (EMethodRef "empty")) (EApp (EApp (EVar "retainedRefPairs") (EVar "libs")) (EVar "program")))) (DoLet false false (PVar "verdicts") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "bind")) (EApp (EApp (EApp (EApp (EApp (EVar "libraryVerdict") (EVar "libs")) (EVar "missing")) (EVar "facts")) (EVar "referrers")) (EVar "bind")))) (EVar "binds"))) (DoLet false false (PTuple (PVar "natives") (PVar "refused")) (EApp (EVar "linkedAndRefused") (EVar "verdicts"))) (DoExpr (ERecordCreate "LibraryLinks" ((fa "natives" (EVar "natives")) (fa "refused" (EVar "refused")) (fa "deadNames" (EApp (EApp (EDictApp "flatMap") (EVar "deadName")) (EVar "verdicts"))) (fa "held" (ERecordCreate "HeldInBytecode" ((fa "synthesized" (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Synthesized")))) (EVar "verdicts"))) (fa "specialised" (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Specialised")))) (EVar "verdicts"))) (fa "lifted" (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Lifted")))) (EVar "verdicts"))) (fa "dead" (EApp (EApp (EDictApp "count") (EVar "isDead")) (EVar "verdicts"))) (fa "kept" (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Kept")))) (EVar "verdicts")))))))))))
(DTypeSig false "deadName" (TyFun (TyCon "LinkVerdict") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "deadName" ((PCon "Dead" (PVar "name"))) (EListLit (EVar "name")))
(DFunDef false "deadName" (PWild) (EListLit))
(DTypeSig false "isDead" (TyFun (TyCon "LinkVerdict") (TyCon "Bool")))
(DFunDef false "isDead" ((PCon "Dead" PWild)) (EVar "True"))
(DFunDef false "isDead" (PWild) (EVar "False"))
(DTypeSig false "linkedAndRefused" (TyFun (TyApp (TyCon "List") (TyCon "LinkVerdict")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "linkedAndRefused" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "linkedAndRefused" ((PCons (PVar "verdict") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "linked") (PVar "refused")) (EApp (EVar "linkedAndRefused") (EVar "rest"))) (DoExpr (EMatch (EVar "verdict") (arm (PCon "Linked" (PVar "name")) () (ETuple (EBinOp "::" (EVar "name") (EVar "linked")) (EVar "refused"))) (arm (PCon "Refused" (PVar "message")) () (ETuple (EVar "linked") (EBinOp "::" (EVar "message") (EVar "refused")))) (arm PWild () (ETuple (EVar "linked") (EVar "refused")))))))
(DTypeSig false "libraryVerdict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "String")) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "LinkVerdict"))))))))
(DFunDef false "libraryVerdict" ((PVar "libs") (PVar "missing") (PVar "facts") (PVar "referrers") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") (PVar "source"))) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid"))) (EListLit) (EMatch (EApp (EApp (EVar "bindingKind") (EVar "name")) (EVar "clauses")) (arm (PCon "Err" (PVar "faults")) () (EIf (EApp (EVar "startsWithDigit") (EVar "source")) (EListLit (EVar "Synthesized")) (EListLit (EApp (EVar "Refused") (EApp (EApp (EVar "S.join") (ELit (LString "; "))) (EVar "faults")))))) (arm (PCon "Ok" (PVar "kind")) () (EBlock (DoLet false false (PVar "defects") (EApp (EVar "missing") (ETuple (EVar "mid") (EVar "source") (EApp (EVar "rowArity") (EVar "kind"))))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "defects")) (EListLit (EIf (EApp (EApp (EApp (EVar "acceptedShape") (EVar "facts")) (EVar "name")) (EVar "clauses")) (EApp (EVar "Linked") (EVar "name")) (EVar "Kept"))) (EIf (EApp (EVar "startsWithDigit") (EVar "source")) (EListLit (EVar "Synthesized")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "referrers")) (arm (PCon "Some" (PVar "referrer")) () (EListLit (EApp (EVar "Refused") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.join") (ELit (LString "; "))) (EVar "defects")))) (ELit (LString ", referenced by "))) (EApp (EVar "$core.display") (EVar "referrer"))) (ELit (LString "")))))) (arm (PCon "None") () (EListLit (EApp (EVar "Dead") (EVar "name"))))))))))))) (arm (PCon "Some" (PCon "GeneratedOrigin" PWild PWild)) () (EMatch (EApp (EApp (EApp (EVar "libraryCopy") (EVar "libs")) (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PLit (LString "dictionary-worker"))) () (EListLit (EVar "Specialised"))) (arm (PCon "Some" (PLit (LString "static-argument-worker"))) () (EListLit (EVar "Specialised"))) (arm (PCon "Some" PWild) () (EListLit (EVar "Lifted"))) (arm (PCon "None") () (EListLit)))) (arm PWild () (EListLit))))
(DTypeSig false "rowArity" (TyFun (TyCon "PackageBindingKind") (TyCon "Int")))
(DFunDef false "rowArity" ((PCon "PackageFunction" (PVar "arity"))) (EVar "arity"))
(DFunDef false "rowArity" ((PCon "PackageGlobal")) (ELit (LInt 0)))
(DTypeSig false "libraryCopy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "libraryCopy" ((PVar "libs") (PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name"))) (ELam ((PVar "mid")) (EIf (EBinOp "&&" (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")) (EApp (EApp (EDictApp "elem") (EVar "family")) (EListLit (ELit (LString "dictionary-worker")) (ELit (LString "static-argument-worker")) (ELit (LString "lifted-local"))))) (EApp (EVar "Some") (EVar "family")) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "startsWithDigit" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsWithDigit" ((PVar "name")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "S.toChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "chars")) (ELit (LInt 0))) (EApp (EVar "Char.isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "chars")))))))
(DTypeSig true "libraryTypeNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "libraryTypeNames" ((PVar "libs") (PCon "CProgram" PWild PWild (PVar "ctorTypes") PWild PWild (PVar "facts"))) (EApp (EMethodRef "toList") (EApp (EVar "Elems.fromList") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EIf (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "constructorModule") (EVar "facts")) (EVar "ty")) (EVar "ctor")))) (EListLit (EVar "ty")) (EListLit)))) (EVar "ctorTypes")))))
(DTypeSig false "acceptedShape" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))))
(DFunDef false "acceptedShape" ((PVar "facts") (PVar "name") (PVar "clauses")) (EMatch (EApp (EApp (EVar "layoutFunction") (EVar "noDeclLoc")) (EVar "clauses")) (arm (PCon "Ok" (PVar "frame")) () (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "captures")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "isEntryPoint") (EVar "facts")) (EVar "name")))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "isEntryPoint" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isEntryPoint" ((PVar "facts") (PVar "name")) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "main"))) (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name"))))
(DTypeSig false "isLibrary" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLibrary" ((PVar "libs") (PVar "mid")) (EBinOp "&&" (EBinOp "/=" (EVar "mid") (ELit (LString ""))) (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "libs"))))
(DData Public "CensusItem" () ((variant "CensusItem" (ConNamed (field "rule" (TyCon "String")) (field "key" (TyCon "String")) (field "label" (TyCon "String"))))) ())
(DTypeSig true "splitCensus" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "splitCensus" ((PVar "libs") (PVar "program")) (EBlock (DoLet false false (PVar "items") (EApp (EApp (EVar "censusItems") (EVar "libs")) (EVar "program"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "rule")) (EMatch (EApp (EApp (EDictApp "count") (ELam ((PVar "item")) (EBinOp "==" (EFieldAccess (EVar "item") "rule") (EVar "rule")))) (EVar "items")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (EVar "rule") (EVar "n"))))))) (EListLit (ELit (LString "C1")) (ELit (LString "C2")) (ELit (LString "C3")) (ELit (LString "C4")) (ELit (LString "C5")) (ELit (LString "C6")))))))
(DTypeSig true "censusItems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CensusItem")))))
(DFunDef false "censusItems" ((PVar "libs") (PAs "program" (PCon "CProgram" (PVar "binds") PWild (PVar "ctorTypes") (PVar "impls") PWild (PVar "facts")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "classifyBind") (EVar "libs")) (EVar "facts"))) (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "classifyImpl") (EVar "libs")) (EVar "facts"))) (EVar "impls"))) (EApp (EApp (EApp (EApp (EVar "typeItems") (EVar "libs")) (EVar "facts")) (EVar "ctorTypes")) (EApp (EApp (EVar "outsideRefs") (EVar "libs")) (EVar "program")))))
(DTypeSig true "censusBlockers" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "CensusItem")))))
(DFunDef false "censusBlockers" ((PVar "libs") (PVar "program")) (EBlock (DoLet false false (PVar "refs") (EApp (EApp (EVar "outsideRefs") (EVar "libs")) (EVar "program"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "item")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "item") "rule") (ELit (LString "C5"))) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "item") "key")) (EVar "refs"))))) (EApp (EApp (EVar "censusItems") (EVar "libs")) (EVar "program"))))))
(DTypeSig false "retainedRefPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "retainedRefPairs" ((PVar "libs") (PAs "program" (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "copies") (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "libraryCopy") (EVar "libs")) (EVar "facts")) (EVar "name"))) (EListLit (ETuple (EVar "name") (EApp (EVar "clausesRefs") (EVar "clauses")))) (EListLit)))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "reachCopies") (EApp (EApp (EVar "outsideRefPairs") (EVar "libs")) (EVar "program"))) (EVar "copies")))))
(DTypeSig false "reachCopies" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "reachCopies" ((PVar "pairs") (PVar "pending")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "Elems.fromList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "pairs")))) (DoLet false false (PTuple (PVar "hit") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "Elems.has") (EVar "name")) (EVar "reached")))) (EVar "pending"))) (DoExpr (EBinOp "++" (EVar "pairs") (EIf (EApp (EMethodRef "isEmpty") (EVar "hit")) (EListLit) (EApp (EApp (EVar "reachCopies") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "name") (PVar "refs"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ref")) (ETuple (EVar "name") (EVar "ref")))) (EVar "refs")))) (EVar "hit"))) (EVar "rest")))))))
(DTypeSig false "outsideRefs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "outsideRefs" ((PVar "libs") (PVar "program")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "outsideRefPairs") (EVar "libs")) (EVar "program"))))
(DTypeSig false "outsideRefPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "outsideRefPairs" ((PVar "libs") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EApp (EVar "bindOutside") (EVar "libs")) (EVar "facts")) (EVar "bind")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ref")) (ETuple (EVar "name") (EVar "ref")))) (EApp (EVar "clausesRefs") (EVar "clauses"))) (EListLit)))) (EVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EIf (EApp (EApp (EApp (EVar "implOutside") (EVar "libs")) (EVar "facts")) (EVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "ref")) (ETuple (EApp (EVar "entryKey") (EVar "entry")) (EVar "ref")))) (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body"))))))) (EListLit)))) (EVar "impls"))))
(DTypeSig false "generatedSource" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "generatedSource" (PWild (PLit (LString "lifted-local")) (PVar "name")) (EMatch (EApp (EVar "reverse") (EApp (EApp (EVar "S.split") (ELit (LString "$"))) (EVar "name"))) (arm (PCons (PLit (LString "lb")) (PCons PWild (PCons PWild (PCons (PVar "mid") PWild)))) () (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))
(DFunDef false "generatedSource" ((PVar "facts") (PLit (LString "dictionary-worker")) (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "S.stripPrefix") (ELit (LString "$specialize$"))) (EVar "name"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "S.indexOf") (ELit (LString ":"))) (EVar "rest"))) (ELam ((PVar "colon")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EApp (EApp (EVar "S.take") (EVar "colon")) (EVar "rest")))) (ELam ((PVar "width")) (EApp (EVar "Some") (EApp (EApp (EVar "originModule") (EVar "facts")) (EApp (EApp (EVar "S.take") (EVar "width")) (EApp (EApp (EVar "S.drop") (EBinOp "+" (EVar "colon") (ELit (LInt 1)))) (EVar "rest"))))))))))))
(DFunDef false "generatedSource" ((PVar "facts") (PLit (LString "static-argument-worker")) (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "GeneratedOrigin" PWild (PCons PWild (PCons (PVar "source") PWild)))) () (EApp (EVar "Some") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "source")))) (arm PWild () (EVar "None"))))
(DFunDef false "generatedSource" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "sourceModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceModule" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig false "bindOutside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "bindOutside" ((PVar "libs") (PVar "facts") (PCon "CBind" (PVar "name") PWild PWild PWild)) (EMatch (EApp (EApp (EVar "sourceModule") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "classifyBind" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CensusItem"))))))
(DFunDef false "classifyBind" ((PVar "libs") (PVar "facts") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EBlock (DoLet false false (PVar "item") (ELam ((PVar "rule") (PVar "label")) (EListLit (EApp (EApp (EApp (EVar "CensusItem") (EVar "rule")) (EVar "name")) (EVar "label"))))) (DoExpr (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid"))) (EListLit) (EMatch (EApp (EApp (EVar "layoutFunction") (EVar "noDeclLoc")) (EVar "clauses")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "layout fault: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "frame")) () (EIf (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EApp (EVar "item") (ELit (LString "C2"))) (EVar "name")) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "captures")) (EApp (EApp (EVar "item") (ELit (LString "C1"))) (EVar "name")) (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "capturing top-level: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))))) (arm (PCon "Some" (PCon "GeneratedOrigin" (PVar "family") PWild)) () (EMatch (EApp (EApp (EApp (EVar "generatedSource") (EVar "facts")) (EVar "family")) (EVar "name")) (arm (PCon "Some" (PVar "mid")) () (EIf (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")) (EApp (EApp (EVar "item") (ELit (LString "C4"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EListLit))) (arm (PCon "None") () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unattributed ")) (EApp (EVar "$core.display") (EVar "family"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (arm (PCon "Some" (PCon "SingleOrigin" PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "single-origin binding: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "Some" (PCon "BuiltinOrigin" (PVar "tag"))) () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "builtin ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "binding with no origin: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))))))
(DTypeSig false "typeModule" (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "typeModule" ((PVar "facts") (PVar "ctorTypes") (PVar "tag")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple PWild (PVar "ty"))) (EBinOp "==" (EVar "ty") (EVar "tag")))) (EVar "ctorTypes")) (arm (PCon "Some" (PTuple (PVar "ctor") PWild)) () (EApp (EApp (EVar "optionOr") (ELit (LString "core"))) (EApp (EApp (EApp (EVar "constructorModule") (EVar "facts")) (EVar "tag")) (EVar "ctor")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "S.lastIndexOf") (ELit (LString "."))) (EVar "tag")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "S.take") (EVar "i")) (EVar "tag"))) (arm (PCon "None") () (ELit (LString "core")))))))
(DTypeSig false "constructorModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "constructorModule" ((PVar "facts") (PVar "ty") (PVar "ctor")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "origins")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EVar "origins") "constructors"))) (ELam ((PVar "rows")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "ctor")) (EVar "rows")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EApp (EVar "Some") (EVar "mid"))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "implOutside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CImplEntry") (TyCon "Bool")))))
(DFunDef false "implOutside" ((PVar "libs") (PVar "facts") (PVar "entry")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "entry"))) (arm (PCon "Some" (PVar "mid")) () (EApp (EVar "not") (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EVar "mid")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "classifyImpl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "CensusItem"))))))
(DFunDef false "classifyImpl" ((PVar "libs") (PVar "facts") (PVar "entry")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString " @ "))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString "")))) (DoLet false false (PVar "item") (ELam ((PVar "rule") (PVar "text")) (EListLit (EApp (EApp (EApp (EVar "CensusItem") (EVar "rule")) (EApp (EVar "entryKey") (EVar "entry"))) (EVar "text"))))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "implOwner") (EVar "facts")) (EApp (EVar "entryKey") (EVar "entry")))) (EApp (EApp (EVar "item") (ELit (LString "C6"))) (EBinOp "++" (EBinOp "++" (ELit (LString "impl with no owner: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "")))) (EIf (EApp (EApp (EApp (EVar "implOutside") (EVar "libs")) (EVar "facts")) (EVar "entry")) (EListLit) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C3"))) (EVar "label"))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild)) () (EApp (EApp (EVar "item") (ELit (LString "C4"))) (EBinOp "++" (EBinOp "++" (ELit (LString "default-method instance: ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "")))))))))))
(DTypeSig false "typeItems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CensusItem")))))))
(DFunDef false "typeItems" ((PVar "libs") (PVar "facts") (PVar "ctorTypes") (PVar "refs")) (EBlock (DoLet false false (PVar "hit") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "ctor")) (EVar "refs")) (EApp (EApp (EVar "isLibrary") (EVar "libs")) (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EVar "ty")))))) (EVar "ctorTypes"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "CensusItem") (ELit (LString "C5"))) (EVar "ty")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "typeModule") (EVar "facts")) (EVar "ctorTypes")) (EVar "ty")))) (ELit (LString ")")))))) (EApp (EMethodRef "toList") (EApp (EVar "Elems.fromList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "hit"))))))))
(DTypeSig true "clausesRefs" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "clausesRefs" ((PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "prependRefs") (ELam ((PVar "seen") (PVar "expr")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "name")) (EBinOp "::" (EVar "name") (EVar "acc")))) (EVar "seen")) (EApp (EVar "nodeRefs") (EVar "expr"))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "pats")) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "foldExpr") (EVar "prependRefs")) (EListLit)) (EVar "body")))))))) (EVar "clauses")))
(DTypeSig false "patRefs" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "patRefs" ((PCon "PCon" (PVar "name") PWild (PVar "ps"))) (EBinOp "::" (EVar "name") (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "ps"))))
(DFunDef false "patRefs" ((PCon "PCons" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "patRefs") (EVar "a")) (EApp (EVar "patRefs") (EVar "b"))))
(DFunDef false "patRefs" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patRefs") (EVar "p")))
(DFunDef false "patRefs" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EDictApp "flatMap") (EVar "patRefs")) (EVar "ps")))
(DFunDef false "patRefs" ((PCon "PRec" (PVar "name") PWild (PVar "fields") PWild)) (EBinOp "::" (EVar "name") (EApp (EApp (EDictApp "flatMap") (EVar "fieldRefs")) (EVar "fields"))))
(DFunDef false "patRefs" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patRefs") (EVar "p")))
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
