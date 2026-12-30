# META
source_lines=465
stages=DESUGAR,MARK
# SOURCE
-- The state of one LLVM emission (`Emit`) and the contexts it carries while a body
-- is emitted, the questions its settings answer, and what an unsupported construct
-- does: panic in `Strict` mode, log a gap in `Record` mode.

import backend.emit_plan.{MethodTables, lookupMethodResult}
import backend.llvm_emit_input.{EmitInput, foreignFacts}
import backend.llvm_emit_types.{LTy(..), FnSig, RawKind, RawWorker, DiscRep}
import backend.llvm_emit_unit_facts.{ForeignFn(..), pickedRows}
import backend.llvm_symbols.{
  LlvmSymbol, Prototype, SymbolDefect, SymbolRegistry
}
import backend.llvm_text_coverage.{CallCoverage, CallModifier}
import backend.package_identity.{PackageSiteMap, IdentityPlan, IdentityDefect}
import backend.trmc_analysis.{SelfRef, DispGroup}
import backend.trmc_analysis.{TrmcVerdicts}
import frontend.ast.{Pat}
import ir.constructor_facts.{ConstructorFacts}
import ir.core_ir.{CExpr, CBind, MethodResultFact, CImplEntry}
import ir.call_modes.{ArityEnv}
import ir.extern_types.{ExternDeclFact}
import map as BM
import support.ordmap.{OrdMap, omLookup, omHasKey}
import support.symbol_origin.{SymbolOrigin(..)}
import support.util.{contains}
import types.runtime_types.{BinderRow}
import types.symbol_origins.{CoreSymbolOrigins}

-- What a construct the emitter has no lowering for does: stop the emission, or note
-- "<binding>\t<reason>" and stand a placeholder in for it, so that one pass finds
-- every gap (`emitProgramGaps`, which discards the text).
public export data GapMode = Strict | Record

-- The destination-passing loop being emitted, if one is.  A function whose tail
-- leaves are `head :: self-call` (`trmcEligible`) is a loop that writes each cell's
-- tail through a destination pointer, so it uses no stack (archive/design/TRMC-DESIGN.md).
-- The leaf emitters (`emitLeafBody`, `emitTrmcBody`) read this to know that a value
-- goes to the destination.  `TrmcOn self arity destSlot loopL exitL paramSlots`: what
-- a self call looks like, its arity, the slot that holds the destination, the labels
-- of the loop's head and exit, and the slot of each parameter.
public export data TrmcCtx =
  | TrmcOff
  | TrmcOn SelfRef Int String String String (List String)

-- The same for a dispatch group, functions that tail-call each other and are emitted
-- as one loop.  `GDispOn root members uslots destSlot exitL`: the group's root and
-- members, the parameter slots they share, the destination slot and the exit label.
public export data GDispCtx =
  | GDispOff
  | GDispOn String (List String) (List String) String String

-- set the binding name attributed to subsequent gaps (the probe sets this per
-- top-level binding / impl entry before emitting it).
export
setGapBind : Emit -> String -> Unit
setGapBind e name = e.curGapBind := name

noteGap : Emit -> String -> Unit
noteGap e reason = noteGapAt e !e.curGapBind reason

export
noteGapAt : Emit -> String -> String -> Unit
noteGapAt e binding reason = e.gapLog := "\{binding}\t\{reason}" :: !e.gapLog

-- The plan holds signature facts lowered once, before emitter construction.
export
methodReturnsSelf : Emit -> String -> String -> Bool
methodReturnsSelf e iface method =
  match lookupMethodResult e.methodResults iface method
    Some row => row.returnsHead
    None => panic "llvm: missing validated method result fact"

export
selfFnParamPositions : Emit -> String -> String -> List Int
selfFnParamPositions e iface method =
  match lookupMethodResult e.methodResults iface method
    Some row => row.callbackPositions
    None => panic "llvm: missing validated method result fact"

-- Set the impl being emitted: its type-head tag, and the names of its parameters that
-- are functions returning the impl's own type (set in `emitGroupBody`).  Cleared after
-- the body, so the next define is not typed by it.
export
setCurImplSelfFns : Emit -> String -> List String -> Unit
setCurImplSelfFns e tag names =
  e.curImplTag := tag
  e.curSelfFnParams := names

export
clearCurImplSelfFns : Emit -> Unit
clearCurImplSelfFns e =
  e.curImplTag := ""
  e.curSelfFnParams := []

-- is `name` a self-returning function param of the impl currently being emitted?
export
isCurSelfFnParam : Emit -> String -> Bool
isCurSelfFnParam e name = contains name !e.curSelfFnParams

-- Report a construct with no lowering, by `gapMode`; one function per result shape.
export
gapE : Emit -> String -> (String, LTy)
gapE e reason = match e.gapMode
  Record =>
    noteGap e reason
    ("0", LTInt)
  Strict => panic reason

export
gapU : Emit -> String -> Unit
gapU e reason = match e.gapMode
  Record => noteGap e reason
  Strict => panic reason

-- gap that returns the unchanged emit env (the bindPattern accumulator).
export
gapEnv : Emit -> String -> OrdMap (String, LTy) -> OrdMap (String, LTy)
gapEnv e reason env = match e.gapMode
  Record =>
    noteGap e reason
    env
  Strict => panic reason

-- gap that returns a placeholder operand word (an unbound dict witness).
export
gapStr : Emit -> String -> String
gapStr e reason = match e.gapMode
  Record =>
    noteGap e reason
    "0"
  Strict => panic reason

-- A define whose body is emitted in tail position: its emitted symbol (`mdk_…`),
-- how many words it takes after its closure word, and whether it takes its own
-- closure word `%clos` first.  A tail call of it is a `musttail call` exactly when
-- its operands fill those parameters, which the emitter checks from this record.
-- The last field is the kind its result is returned as.
public export data TailDefine = TailDefine String Int Bool RawKind

public export data ClauseReturn =
  | JoinValue
  -- the arms join with a value of this kind, held raw, in the result slot
  | JoinRaw RawKind
  | NativeTail TailDefine
  | VmTransfer
  | PackageTail TailDefine

public export data PackageCallbacks = PackageCallbacks {
  targets : OrdMap Int,
  closures : Ref (OrdMap String),
  lifted : Ref (List String),
}

public export data Emit = Emit {
  input : EmitInput,
  implNames : Ref (OrdMap (OrdMap String)),
  defaultNames : Ref (OrdMap (OrdMap (OrdMap String))),
  -- the gensym id every per-scope counter starts from (`EmitStateConfig.counter0`
  -- — 0 for the prelude half, `programHalfIdBase` for the program half).
  counter0 : Int,
  -- the plan's self-recursive TRMC verdict (`EmitPlan.trmc`)
  trmc : TrmcVerdicts,
  methodResults : OrdMap (OrdMap MethodResultFact),
  -- the scope every lifted name minted right now is attributed to, and the value
  -- the `; mdk-module` marker carries: a module id, an impl
  -- group's own key (`impl:List_eq`), or `program`.
  curModule : Ref String,
  -- the define head of the binding being emitted, when a unit gives it one of
  -- its own (`unitLinkage`)
  bindLinkage : Ref String,
  -- one gensym counter PER scope, keyed by `curModule`'s word.
  counters : Ref (OrdMap Int),
  buf : Ref (List String),
  fnNames : Ref (List String),
  -- what every binder of the program holds (`DeclFacts.factBinders`), keyed by
  -- the ordinal of the row's id
  binderRows : BM.Map Int BinderRow,
  symbolOrigins : Option CoreSymbolOrigins,
  externFacts : OrdMap ExternDeclFact,
  nativePrototypes : List ExternDeclFact,
  -- the super count of each interface word (`DeclFacts.factSupers`); a word
  -- absent from it has no supers
  superCounts : OrdMap Int,
  -- each top-level value binding's stamped type, by name
  globalTys : OrdMap LTy,
  lams : Ref (List String),
  entryAllocas : Ref (List String),
  implEntries : Ref (List CImplEntry),
  implGroups : Ref (List ImplGroup),
  -- the defined arity of every top-level binding, constructor and impl entry of
  -- the program being emitted (`core_ir_lower.programArities`)
  arities : ArityEnv,
  globalsReg : Ref (OrdMap (Bool, LTy)),
  gapMode : GapMode,
  gapLog : Ref (List String),
  curGapBind : Ref String,
  defineCounter : Ref Int,
  -- The two tables below are keyed by a closure cell's word, so a later binding of
  -- the same name cannot be taken for this one.  The word can be a `%tN` register,
  -- unique only in its define, so both belong to the define (`beginDefine`).
  --
  -- the closures known to return a Float (`recordClosureResult`), so that a call of
  -- one is typed so (`indirectRetTy`)
  closureRetTy : Ref (List (String, LTy)),
  -- the symbol and arity of each local function every use of which is a saturated
  -- call (`closureUses`), so that a call of it names the define and does not load
  -- the cell's code word (`emitIndirect`)
  directFn : Ref (List (String, (String, Int))),
  trmcCtx : Ref TrmcCtx,
  gDispCtx : Ref GDispCtx,
  -- The define whose match leaves are in function tail position (a clause chain,
  -- or a body-level match `emitFnBody` reached): a leaf flagged as the tail call
  -- returns its result straight from the leaf (`emitArmBody`).  Saved and cleared
  -- at the same places as `trmcCtx`, and read after it and `gDispCtx`.
  clauseReturn : Ref ClauseReturn,
  nativeCallModifier : Ref CallModifier,
  gDispGroups : Ref (List DispGroup),
  gDispBinds : Ref (List CBind),
  gDispBindMap : Ref (OrdMap CBind),
  curImplTag : Ref String,
  curSelfFnParams : Ref (List String),
  knownFnMap : Ref (Option (OrdMap Unit)),
  constructorFacts : ConstructorFacts,
  -- what `typeRoster` answered for each type asked about
  typeRosters : Ref (OrdMap (Option Roster)),
  sigMap : Ref (Option (OrdMap FnSig)),
  implsByMethod : Ref (Option (OrdMap MethodImpls)),
  implMethodSet : Ref (Option (OrdMap Unit)),
  identity : Result (List IdentityDefect) IdentityPlan,
  -- the program's method tables (`EmitPlan.methodTables`)
  methodTables : MethodTables,
  -- every impl group, keyed by its position in `EmitPlan.implGroups`
  implGroupAt : Ref (OrdMap ImplGroup),
  -- the slot closures emitted so far, keyed by instance key and slot index
  slotCache : Ref (OrdMap String),
  -- while an inherited default's body is emitted: its receiver parameter and its
  -- interface's super and slot counts (`receiverIndex`)
  defaultReceiver : Ref (Option (String, Int, Int)),
  -- the `@mdk.supers.*` constants written so far (`superCountGlobal`)
  superCountGlobals : Ref (OrdMap Unit),
  -- Slot and vector adapters are shared by arity within each emission.
  sharedCallHelpers : Ref (OrdMap Unit),
  vectorArities : Ref (List Int),
  -- constant dict / closure cells already emitted, keyed by `constCellKey`
  -- (scope word + initializer text), so a cell is deduped only WITHIN the scope
  -- that minted it — see `constCellKey`.
  dictConstCache : Ref (OrdMap String),
  staticCells : Option (Ref (List (String, Int))),
  -- String-literal cells already emitted, keyed by `constCellKey` (scope word +
  -- literal text) and mapping to the minted global's name — see `emitLit`.
  strLitCache : Ref (OrdMap String),
  closConstCache : Ref (OrdMap String),
  floatClosureFns : Ref (List String),
  -- the functions with a raw worker (`rawWorkerOf`, `floatFnOf`), by name; built once per
  -- program, since a call site can precede its callee's define.
  rawWorkers : Ref (OrdMap RawWorker),
  -- the trap entries called with a site (`emitTrapCall`), in first-call order,
  -- reversed; each one's `_at` declare is emitted once.
  packageSites : Option (Ref PackageSiteMap),
  packageCallbacks : Option PackageCallbacks,
  siteTraps : Ref (List String),
  -- the symbol of each site table of another unit this unit's text loads from
  siteRefs : Ref (OrdMap Unit),
  -- A bytecode host reserves the package's file-id range and keeps the
  -- writable site-table symbol expected by earlier ABI-compatible runtimes.
  loadsObjects : Ref Bool,
  -- the module's physical symbols (backend/llvm_symbols.mdk), the defects found
  -- registering them, latest first, and the binding whose emission is running
  symbols : Ref SymbolRegistry,
  coverage : Ref CallCoverage,
  excusedCalls : Ref (List LlvmSymbol),
  symbolDefects : Ref (List SymbolDefect),
  symOrigin : Ref SymbolOrigin,
  -- inside `emitAsDeclares`: the top-level defines its walk wrote, latest first
  hiddenDefines : Ref (Option (List (String, Prototype))),
  -- each `define internal` header written, by name: its prototype
  internalDefines : Ref (OrdMap Prototype),
  -- a unit's defines and globals with external linkage, by symbol
  exported : Ref (OrdMap Prototype),
  -- those of them written for a binding the unit hides (`UnitInput.unitHidden`)
  keptSymbols : Ref (OrdMap Prototype),
  -- the symbols of other units the unit's text declares (`declareForeign`),
  -- last first
  declaredForeign : Ref (List String),
  -- the constructors of each type a dispatch chain tested a tag against,
  -- which it reads by the type and not by a constructor the program names
  -- (`emitArgDispatchChain`)
  rostersAsked : Ref (List String),
  -- the impl entries of other units, by `foreignImplKey`
  foreignImpls : OrdMap Unit,
  -- the or-pattern join blocks of the decision tree being emitted (`emitTreeShared`)
  orScope : Ref (Option OrScope),
}

-- the main output buffer ref (needed for the save/restore swap that
-- redirects emission of a lifted lambda's `define` into the side buffer).
export
bufRef : Emit -> Ref (List String)
bufRef e = e.buf

-- The defines lifted out of the bodies emitted so far, latest first.
export
lamsRef : Emit -> Ref (List String)
lamsRef e = e.lams

-- The program's impl entries of one method: all of them in program order, and the
-- same ones by instance key.  A site whose route names an instance (`implForSite`)
-- reads only that key's entries, so a site costs the same however many instances
-- its method has.
--
-- An impl reachable through two re-exports is listed twice (#126); only the last in
-- program order is kept.
public export data MethodImpls = MethodImpls {
  inOrder : List CImplEntry,
  byKey : OrdMap (List CImplEntry),
}

export
identityOf : Emit -> IdentityPlan
identityOf e = match e.identity
  Ok identity => identity
  Err _ => panic "llvm: invalid identity plan"

-- Which half of a program this emission is, when the prelude is a separate object
-- (MEDAKA_EMIT_HALF).  A dictionary-routed call names a slot and no impl, so a
-- program's impls are not in the prelude's bodies and one prelude object serves every
-- program.
--
--   whole    one module holds all the Medaka code of the link, so its functions are
--            `internal`.
--   prelude  core.mdk alone, as a library: its globals and `mdk.init.core` are
--            defined, there is no `@mdk_program_main`, and the slot wrappers that
--            belong to a program are declared.
--   program  the whole program, each prelude define replaced by a `declare`
--            (`emitAsDeclares`).  The prelude's bodies are still walked, because the
--            walk registers the wrappers the prelude object declares.
--
-- Both halves need dead code elimination off, as the emit driver leaves it: a prelude
-- object pruned for one program lacks what another reaches, and a program half that
-- walks fewer prelude bodies does not define every wrapper the object declares.  The
-- linker's `--gc-sections` drops what is unused.
export
emitHalfWhole : Int
emitHalfWhole = 0

export
emitHalfPrelude : Int
emitHalfPrelude = 1

export
emitHalfProgram : Int
emitHalfProgram = 2

-- Whether the module is a library package: it has no `main`, and defines every
-- symbol internally.
export
packageMode : EmitInput -> Bool
packageMode input = input.noMain

-- Whether the module is a library half, which defines no program entry: the
-- prelude half or a library package.
export
libraryHalf : EmitInput -> Bool
libraryHalf input =
  input.emitHalf == emitHalfPrelude || packageMode input || unitLibrary input

-- Whether the unit tells the units after it of its binding [name].
export
toldBinding : EmitInput -> String -> Bool
toldBinding input name = match input.unitInput
  Some unit => not (omHasKey name unit.unitHidden)
  None => False

-- Whether the unit tells the units after it of a symbol written for [origin].
export
toldOrigin : EmitInput -> SymbolOrigin -> Bool
toldOrigin input (SymbolOrigin binding _ _ _) = toldBinding input binding

export
unitMode : EmitInput -> Bool
unitMode input = isSome input.unitInput

-- a unit other than the entry's, which defines no program entry
unitLibrary : EmitInput -> Bool
unitLibrary input = match input.unitInput
  Some unit => not unit.unitEntry
  None => False

-- [own] and the raw workers of other units' functions.
export
withForeignRaw : Emit -> OrdMap RawWorker -> OrdMap RawWorker
withForeignRaw e own =
  BM.union
    (pickedRows
      ((fn : ForeignFn) => fn.ffRaw)
      (foreignFacts e.input).ufFunctions)
    own

-- Is this top-level bind / impl group one whose define lives in `prelude.o`?
-- Only a program half has any (`emitHalfProgram`).
export
hiddenBind : Emit -> String -> Bool
hiddenBind e name =
  e.input.emitHalf == emitHalfProgram && contains name e.input.preludeBinds

-- One instance's method, emitted as one define: the method, its type-head tag, the
-- instance's canonical key, the tag its symbol carries, the dispatch positions, the
-- arity, the clauses in source order, and the define's name.  Core holds an entry for
-- each clause; the clauses of one (method, tag) are gathered here.
public export data ImplGroup =
  ImplGroup String String String String (List Int) Int (List (List Pat, CExpr)) String

-- Several leaves can select one arm: an or-pattern arm reaches the tree as several
-- candidate arms (`CArm` then `CArmAlt`s naming it), and an arm with a wildcard over
-- a column an earlier arm tests has a leaf under each head of it.  A leaf of a
-- shared arm (`sharedArms`) binds its own variables, then branches to the arm's one
-- join block through an edge block of its own; the join block takes each variable as
-- a `phi` over those edges and emits the body once.  The join blocks are emitted
-- after the whole tree, when every edge is known.  A tree with no shared arm keeps
-- no scope.
public export data OrScope = OrScope {
  -- the arms whose body is shared
  osOwners : OrdMap Unit,
  -- the join blocks opened so far, in the order they opened
  osJoins : List OrJoin,
}

-- one arm's join block: its label, the variables it receives with their static
-- types, the env the tree was entered with, the body, and the edges into it,
-- latest first, each with the variables' operands in `ojNames` order
public export data OrJoin = OrJoin {
  ojOwner : Int,
  ojLabel : String,
  ojNames : List String,
  ojTys : List LTy,
  ojEnv : OrdMap (String, LTy),
  ojBody : CExpr,
  ojEdges : List (String, List String),
}

-- A type's constructors, the same as a set, and the representation they give its
-- values.
public export data Roster = Roster {
  roNames : List String,
  roSet : OrdMap Unit,
  roRep : DiscRep,
}

export
isOwnClosure : OrdMap (String, LTy) -> String -> Bool
isOwnClosure env f = match omLookup f env
  Some (w, _) => w == "%clos"
  None => False

export
tailDefineSym : TailDefine -> String
tailDefineSym (TailDefine sym _ _ _) = sym

export
tailDefineRet : TailDefine -> RawKind
tailDefineRet (TailDefine _ _ _ ret) = ret

public export data VmRegistration =
  | NoRegistration
  | RegisterCells
  | RegisterExports
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "MethodTables" false) (mem "lookupMethodResult" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false) (mem "foreignFacts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" false) (mem "RawKind" false) (mem "RawWorker" false) (mem "DiscRep" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "ForeignFn" true) (mem "pickedRows" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmSymbol" false) (mem "Prototype" false) (mem "SymbolDefect" false) (mem "SymbolRegistry" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallCoverage" false) (mem "CallModifier" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageSiteMap" false) (mem "IdentityPlan" false) (mem "IdentityDefect" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" false) (mem "DispGroup" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "TrmcVerdicts" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "CBind" false) (mem "MethodResultFact" false) (mem "CImplEntry" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "ArityEnv" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "CoreSymbolOrigins" false))))
(DData Public "GapMode" () ((variant "Strict" (ConPos)) (variant "Record" (ConPos))) ())
(DData Public "TrmcCtx" () ((variant "TrmcOff" (ConPos)) (variant "TrmcOn" (ConPos (TyCon "SelfRef") (TyCon "Int") (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Public "GDispCtx" () ((variant "GDispOff" (ConPos)) (variant "GDispOn" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "setGapBind" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "setGapBind" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curGapBind")) (EVar "name")))
(DTypeSig false "noteGap" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteGap" ((PVar "e") (PVar "reason")) (EApp (EApp (EApp (EVar "noteGapAt") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "e") "curGapBind"))) (EVar "reason")))
(DTypeSig true "noteGapAt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteGapAt" ((PVar "e") (PVar "binding") (PVar "reason")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gapLog")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "binding"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))) (EUnOp "!" (EFieldAccess (EVar "e") "gapLog")))))
(DTypeSig true "methodReturnsSelf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "methodReturnsSelf" ((PVar "e") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EVar "lookupMethodResult") (EFieldAccess (EVar "e") "methodResults")) (EVar "iface")) (EVar "method")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "returnsHead")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: missing validated method result fact"))))))
(DTypeSig true "selfFnParamPositions" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "selfFnParamPositions" ((PVar "e") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EVar "lookupMethodResult") (EFieldAccess (EVar "e") "methodResults")) (EVar "iface")) (EVar "method")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "callbackPositions")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: missing validated method result fact"))))))
(DTypeSig true "setCurImplSelfFns" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "setCurImplSelfFns" ((PVar "e") (PVar "tag") (PVar "names")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curImplTag")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curSelfFnParams")) (EVar "names")))))
(DTypeSig true "clearCurImplSelfFns" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "clearCurImplSelfFns" ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curImplTag")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curSelfFnParams")) (EListLit)))))
(DTypeSig true "isCurSelfFnParam" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCurSelfFnParam" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "curSelfFnParams"))))
(DTypeSig true "gapE" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "gapE" ((PVar "e") (PVar "reason")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (EBlock (DoExpr (EApp (EApp (EVar "noteGap") (EVar "e")) (EVar "reason"))) (DoExpr (ETuple (ELit (LString "0")) (EVar "LTInt"))))) (arm (PCon "Strict") () (EApp (EVar "panic") (EVar "reason")))))
(DTypeSig true "gapU" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "gapU" ((PVar "e") (PVar "reason")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (EApp (EApp (EVar "noteGap") (EVar "e")) (EVar "reason"))) (arm (PCon "Strict") () (EApp (EVar "panic") (EVar "reason")))))
(DTypeSig true "gapEnv" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "gapEnv" ((PVar "e") (PVar "reason") (PVar "env")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (EBlock (DoExpr (EApp (EApp (EVar "noteGap") (EVar "e")) (EVar "reason"))) (DoExpr (EVar "env")))) (arm (PCon "Strict") () (EApp (EVar "panic") (EVar "reason")))))
(DTypeSig true "gapStr" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "gapStr" ((PVar "e") (PVar "reason")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (EBlock (DoExpr (EApp (EApp (EVar "noteGap") (EVar "e")) (EVar "reason"))) (DoExpr (ELit (LString "0"))))) (arm (PCon "Strict") () (EApp (EVar "panic") (EVar "reason")))))
(DData Public "TailDefine" () ((variant "TailDefine" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Bool") (TyCon "RawKind")))) ())
(DData Public "ClauseReturn" () ((variant "JoinValue" (ConPos)) (variant "JoinRaw" (ConPos (TyCon "RawKind"))) (variant "NativeTail" (ConPos (TyCon "TailDefine"))) (variant "VmTransfer" (ConPos)) (variant "PackageTail" (ConPos (TyCon "TailDefine")))) ())
(DData Public "PackageCallbacks" () ((variant "PackageCallbacks" (ConNamed (field "targets" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "closures" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "lifted" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "Emit" () ((variant "Emit" (ConNamed (field "input" (TyCon "EmitInput")) (field "implNames" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String"))))) (field "defaultNames" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))))) (field "counter0" (TyCon "Int")) (field "trmc" (TyCon "TrmcVerdicts")) (field "methodResults" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "MethodResultFact")))) (field "curModule" (TyApp (TyCon "Ref") (TyCon "String"))) (field "bindLinkage" (TyApp (TyCon "Ref") (TyCon "String"))) (field "counters" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "buf" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "fnNames" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "binderRows" (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow"))) (field "symbolOrigins" (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins"))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "nativePrototypes" (TyApp (TyCon "List") (TyCon "ExternDeclFact"))) (field "superCounts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "globalTys" (TyApp (TyCon "OrdMap") (TyCon "LTy"))) (field "lams" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "entryAllocas" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "implEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "CImplEntry")))) (field "implGroups" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ImplGroup")))) (field "arities" (TyCon "ArityEnv")) (field "globalsReg" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy"))))) (field "gapMode" (TyCon "GapMode")) (field "gapLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "curGapBind" (TyApp (TyCon "Ref") (TyCon "String"))) (field "defineCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "closureRetTy" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LTy"))))) (field "directFn" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int")))))) (field "trmcCtx" (TyApp (TyCon "Ref") (TyCon "TrmcCtx"))) (field "gDispCtx" (TyApp (TyCon "Ref") (TyCon "GDispCtx"))) (field "clauseReturn" (TyApp (TyCon "Ref") (TyCon "ClauseReturn"))) (field "nativeCallModifier" (TyApp (TyCon "Ref") (TyCon "CallModifier"))) (field "gDispGroups" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "DispGroup")))) (field "gDispBinds" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "CBind")))) (field "gDispBindMap" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "CBind")))) (field "curImplTag" (TyApp (TyCon "Ref") (TyCon "String"))) (field "curSelfFnParams" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "knownFnMap" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) (field "constructorFacts" (TyCon "ConstructorFacts")) (field "typeRosters" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Roster"))))) (field "sigMap" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "FnSig"))))) (field "implsByMethod" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "MethodImpls"))))) (field "implMethodSet" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) (field "identity" (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "IdentityPlan"))) (field "methodTables" (TyCon "MethodTables")) (field "implGroupAt" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ImplGroup")))) (field "slotCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "defaultReceiver" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))) (field "superCountGlobals" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "sharedCallHelpers" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "vectorArities" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "dictConstCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "staticCells" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))) (field "strLitCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "closConstCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "floatClosureFns" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rawWorkers" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "RawWorker")))) (field "packageSites" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "PackageSiteMap")))) (field "packageCallbacks" (TyApp (TyCon "Option") (TyCon "PackageCallbacks"))) (field "siteTraps" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "siteRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "loadsObjects" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "symbols" (TyApp (TyCon "Ref") (TyCon "SymbolRegistry"))) (field "coverage" (TyApp (TyCon "Ref") (TyCon "CallCoverage"))) (field "excusedCalls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LlvmSymbol")))) (field "symbolDefects" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "SymbolDefect")))) (field "symOrigin" (TyApp (TyCon "Ref") (TyCon "SymbolOrigin"))) (field "hiddenDefines" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Prototype")))))) (field "internalDefines" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Prototype")))) (field "exported" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Prototype")))) (field "keptSymbols" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Prototype")))) (field "declaredForeign" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rostersAsked" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "foreignImpls" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "orScope" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "OrScope"))))))) ())
(DTypeSig true "bufRef" (TyFun (TyCon "Emit") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "bufRef" ((PVar "e")) (EFieldAccess (EVar "e") "buf"))
(DTypeSig true "lamsRef" (TyFun (TyCon "Emit") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lamsRef" ((PVar "e")) (EFieldAccess (EVar "e") "lams"))
(DData Public "MethodImpls" () ((variant "MethodImpls" (ConNamed (field "inOrder" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "byKey" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))) ())
(DTypeSig true "identityOf" (TyFun (TyCon "Emit") (TyCon "IdentityPlan")))
(DFunDef false "identityOf" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "identity") (arm (PCon "Ok" (PVar "identity")) () (EVar "identity")) (arm (PCon "Err" PWild) () (EApp (EVar "panic") (ELit (LString "llvm: invalid identity plan"))))))
(DTypeSig true "emitHalfWhole" (TyCon "Int"))
(DFunDef false "emitHalfWhole" () (ELit (LInt 0)))
(DTypeSig true "emitHalfPrelude" (TyCon "Int"))
(DFunDef false "emitHalfPrelude" () (ELit (LInt 1)))
(DTypeSig true "emitHalfProgram" (TyCon "Int"))
(DFunDef false "emitHalfProgram" () (ELit (LInt 2)))
(DTypeSig true "packageMode" (TyFun (TyCon "EmitInput") (TyCon "Bool")))
(DFunDef false "packageMode" ((PVar "input")) (EFieldAccess (EVar "input") "noMain"))
(DTypeSig true "libraryHalf" (TyFun (TyCon "EmitInput") (TyCon "Bool")))
(DFunDef false "libraryHalf" ((PVar "input")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "input") "emitHalf") (EVar "emitHalfPrelude")) (EApp (EVar "packageMode") (EVar "input"))) (EApp (EVar "unitLibrary") (EVar "input"))))
(DTypeSig true "toldBinding" (TyFun (TyCon "EmitInput") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "toldBinding" ((PVar "input") (PVar "name")) (EMatch (EFieldAccess (EVar "input") "unitInput") (arm (PCon "Some" (PVar "unit")) () (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "unit") "unitHidden")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "toldOrigin" (TyFun (TyCon "EmitInput") (TyFun (TyCon "SymbolOrigin") (TyCon "Bool"))))
(DFunDef false "toldOrigin" ((PVar "input") (PCon "SymbolOrigin" (PVar "binding") PWild PWild PWild)) (EApp (EApp (EVar "toldBinding") (EVar "input")) (EVar "binding")))
(DTypeSig true "unitMode" (TyFun (TyCon "EmitInput") (TyCon "Bool")))
(DFunDef false "unitMode" ((PVar "input")) (EApp (EVar "isSome") (EFieldAccess (EVar "input") "unitInput")))
(DTypeSig false "unitLibrary" (TyFun (TyCon "EmitInput") (TyCon "Bool")))
(DFunDef false "unitLibrary" ((PVar "input")) (EMatch (EFieldAccess (EVar "input") "unitInput") (arm (PCon "Some" (PVar "unit")) () (EApp (EVar "not") (EFieldAccess (EVar "unit") "unitEntry"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "withForeignRaw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "RawWorker")) (TyApp (TyCon "OrdMap") (TyCon "RawWorker")))))
(DFunDef false "withForeignRaw" ((PVar "e") (PVar "own")) (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "pickedRows") (ELam ((PVar "fn")) (ELet false PWild (EAnnot (EVar "fn") (TyCon "ForeignFn")) (EFieldAccess (EVar "fn") "ffRaw")))) (EFieldAccess (EApp (EVar "foreignFacts") (EFieldAccess (EVar "e") "input")) "ufFunctions"))) (EVar "own")))
(DTypeSig true "hiddenBind" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hiddenBind" ((PVar "e") (PVar "name")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfProgram")) (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "e") "input") "preludeBinds"))))
(DData Public "ImplGroup" () ((variant "ImplGroup" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "String")))) ())
(DData Public "OrScope" () ((variant "OrScope" (ConNamed (field "osOwners" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "osJoins" (TyApp (TyCon "List") (TyCon "OrJoin")))))) ())
(DData Public "OrJoin" () ((variant "OrJoin" (ConNamed (field "ojOwner" (TyCon "Int")) (field "ojLabel" (TyCon "String")) (field "ojNames" (TyApp (TyCon "List") (TyCon "String"))) (field "ojTys" (TyApp (TyCon "List") (TyCon "LTy"))) (field "ojEnv" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))) (field "ojBody" (TyCon "CExpr")) (field "ojEdges" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DData Public "Roster" () ((variant "Roster" (ConNamed (field "roNames" (TyApp (TyCon "List") (TyCon "String"))) (field "roSet" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "roRep" (TyCon "DiscRep"))))) ())
(DTypeSig true "isOwnClosure" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isOwnClosure" ((PVar "env") (PVar "f")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "w") PWild)) () (EBinOp "==" (EVar "w") (ELit (LString "%clos")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "tailDefineSym" (TyFun (TyCon "TailDefine") (TyCon "String")))
(DFunDef false "tailDefineSym" ((PCon "TailDefine" (PVar "sym") PWild PWild PWild)) (EVar "sym"))
(DTypeSig true "tailDefineRet" (TyFun (TyCon "TailDefine") (TyCon "RawKind")))
(DFunDef false "tailDefineRet" ((PCon "TailDefine" PWild PWild PWild (PVar "ret"))) (EVar "ret"))
(DData Public "VmRegistration" () ((variant "NoRegistration" (ConPos)) (variant "RegisterCells" (ConPos)) (variant "RegisterExports" (ConPos))) ())
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "MethodTables" false) (mem "lookupMethodResult" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false) (mem "foreignFacts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "FnSig" false) (mem "RawKind" false) (mem "RawWorker" false) (mem "DiscRep" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "ForeignFn" true) (mem "pickedRows" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmSymbol" false) (mem "Prototype" false) (mem "SymbolDefect" false) (mem "SymbolRegistry" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallCoverage" false) (mem "CallModifier" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageSiteMap" false) (mem "IdentityPlan" false) (mem "IdentityDefect" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" false) (mem "DispGroup" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "TrmcVerdicts" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" false) (mem "CBind" false) (mem "MethodResultFact" false) (mem "CImplEntry" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "ArityEnv" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "CoreSymbolOrigins" false))))
(DData Public "GapMode" () ((variant "Strict" (ConPos)) (variant "Record" (ConPos))) ())
(DData Public "TrmcCtx" () ((variant "TrmcOff" (ConPos)) (variant "TrmcOn" (ConPos (TyCon "SelfRef") (TyCon "Int") (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Public "GDispCtx" () ((variant "GDispOff" (ConPos)) (variant "GDispOn" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "setGapBind" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "setGapBind" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curGapBind")) (EVar "name")))
(DTypeSig false "noteGap" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteGap" ((PVar "e") (PVar "reason")) (EApp (EApp (EApp (EVar "noteGapAt") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "e") "curGapBind"))) (EVar "reason")))
(DTypeSig true "noteGapAt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteGapAt" ((PVar "e") (PVar "binding") (PVar "reason")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gapLog")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "binding"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))) (EUnOp "!" (EFieldAccess (EVar "e") "gapLog")))))
(DTypeSig true "methodReturnsSelf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "methodReturnsSelf" ((PVar "e") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EVar "lookupMethodResult") (EFieldAccess (EVar "e") "methodResults")) (EVar "iface")) (EVar "method")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "returnsHead")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: missing validated method result fact"))))))
(DTypeSig true "selfFnParamPositions" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "selfFnParamPositions" ((PVar "e") (PVar "iface") (PVar "method")) (EMatch (EApp (EApp (EApp (EVar "lookupMethodResult") (EFieldAccess (EVar "e") "methodResults")) (EVar "iface")) (EVar "method")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "callbackPositions")) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "llvm: missing validated method result fact"))))))
(DTypeSig true "setCurImplSelfFns" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "setCurImplSelfFns" ((PVar "e") (PVar "tag") (PVar "names")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curImplTag")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curSelfFnParams")) (EVar "names")))))
(DTypeSig true "clearCurImplSelfFns" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "clearCurImplSelfFns" ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curImplTag")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "curSelfFnParams")) (EListLit)))))
(DTypeSig true "isCurSelfFnParam" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCurSelfFnParam" ((PVar "e") (PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "e") "curSelfFnParams"))))
(DTypeSig true "gapE" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "gapE" ((PVar "e") (PVar "reason")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (EBlock (DoExpr (EApp (EApp (EVar "noteGap") (EVar "e")) (EVar "reason"))) (DoExpr (ETuple (ELit (LString "0")) (EVar "LTInt"))))) (arm (PCon "Strict") () (EApp (EVar "panic") (EVar "reason")))))
(DTypeSig true "gapU" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "gapU" ((PVar "e") (PVar "reason")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (EApp (EApp (EVar "noteGap") (EVar "e")) (EVar "reason"))) (arm (PCon "Strict") () (EApp (EVar "panic") (EVar "reason")))))
(DTypeSig true "gapEnv" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "gapEnv" ((PVar "e") (PVar "reason") (PVar "env")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (EBlock (DoExpr (EApp (EApp (EVar "noteGap") (EVar "e")) (EVar "reason"))) (DoExpr (EVar "env")))) (arm (PCon "Strict") () (EApp (EVar "panic") (EVar "reason")))))
(DTypeSig true "gapStr" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "gapStr" ((PVar "e") (PVar "reason")) (EMatch (EFieldAccess (EVar "e") "gapMode") (arm (PCon "Record") () (EBlock (DoExpr (EApp (EApp (EVar "noteGap") (EVar "e")) (EVar "reason"))) (DoExpr (ELit (LString "0"))))) (arm (PCon "Strict") () (EApp (EVar "panic") (EVar "reason")))))
(DData Public "TailDefine" () ((variant "TailDefine" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Bool") (TyCon "RawKind")))) ())
(DData Public "ClauseReturn" () ((variant "JoinValue" (ConPos)) (variant "JoinRaw" (ConPos (TyCon "RawKind"))) (variant "NativeTail" (ConPos (TyCon "TailDefine"))) (variant "VmTransfer" (ConPos)) (variant "PackageTail" (ConPos (TyCon "TailDefine")))) ())
(DData Public "PackageCallbacks" () ((variant "PackageCallbacks" (ConNamed (field "targets" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "closures" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "lifted" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "Emit" () ((variant "Emit" (ConNamed (field "input" (TyCon "EmitInput")) (field "implNames" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String"))))) (field "defaultNames" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))))) (field "counter0" (TyCon "Int")) (field "trmc" (TyCon "TrmcVerdicts")) (field "methodResults" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "MethodResultFact")))) (field "curModule" (TyApp (TyCon "Ref") (TyCon "String"))) (field "bindLinkage" (TyApp (TyCon "Ref") (TyCon "String"))) (field "counters" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "buf" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "fnNames" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "binderRows" (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow"))) (field "symbolOrigins" (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins"))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "nativePrototypes" (TyApp (TyCon "List") (TyCon "ExternDeclFact"))) (field "superCounts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "globalTys" (TyApp (TyCon "OrdMap") (TyCon "LTy"))) (field "lams" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "entryAllocas" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "implEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "CImplEntry")))) (field "implGroups" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ImplGroup")))) (field "arities" (TyCon "ArityEnv")) (field "globalsReg" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy"))))) (field "gapMode" (TyCon "GapMode")) (field "gapLog" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "curGapBind" (TyApp (TyCon "Ref") (TyCon "String"))) (field "defineCounter" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "closureRetTy" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LTy"))))) (field "directFn" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int")))))) (field "trmcCtx" (TyApp (TyCon "Ref") (TyCon "TrmcCtx"))) (field "gDispCtx" (TyApp (TyCon "Ref") (TyCon "GDispCtx"))) (field "clauseReturn" (TyApp (TyCon "Ref") (TyCon "ClauseReturn"))) (field "nativeCallModifier" (TyApp (TyCon "Ref") (TyCon "CallModifier"))) (field "gDispGroups" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "DispGroup")))) (field "gDispBinds" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "CBind")))) (field "gDispBindMap" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "CBind")))) (field "curImplTag" (TyApp (TyCon "Ref") (TyCon "String"))) (field "curSelfFnParams" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "knownFnMap" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) (field "constructorFacts" (TyCon "ConstructorFacts")) (field "typeRosters" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Roster"))))) (field "sigMap" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "FnSig"))))) (field "implsByMethod" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "MethodImpls"))))) (field "implMethodSet" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))) (field "identity" (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "IdentityPlan"))) (field "methodTables" (TyCon "MethodTables")) (field "implGroupAt" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "ImplGroup")))) (field "slotCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "defaultReceiver" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))) (field "superCountGlobals" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "sharedCallHelpers" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "vectorArities" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "dictConstCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "staticCells" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))) (field "strLitCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "closConstCache" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "floatClosureFns" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rawWorkers" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "RawWorker")))) (field "packageSites" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "PackageSiteMap")))) (field "packageCallbacks" (TyApp (TyCon "Option") (TyCon "PackageCallbacks"))) (field "siteTraps" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "siteRefs" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "loadsObjects" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "symbols" (TyApp (TyCon "Ref") (TyCon "SymbolRegistry"))) (field "coverage" (TyApp (TyCon "Ref") (TyCon "CallCoverage"))) (field "excusedCalls" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "LlvmSymbol")))) (field "symbolDefects" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "SymbolDefect")))) (field "symOrigin" (TyApp (TyCon "Ref") (TyCon "SymbolOrigin"))) (field "hiddenDefines" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Prototype")))))) (field "internalDefines" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Prototype")))) (field "exported" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Prototype")))) (field "keptSymbols" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Prototype")))) (field "declaredForeign" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "rostersAsked" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))) (field "foreignImpls" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "orScope" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "OrScope"))))))) ())
(DTypeSig true "bufRef" (TyFun (TyCon "Emit") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "bufRef" ((PVar "e")) (EFieldAccess (EVar "e") "buf"))
(DTypeSig true "lamsRef" (TyFun (TyCon "Emit") (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lamsRef" ((PVar "e")) (EFieldAccess (EVar "e") "lams"))
(DData Public "MethodImpls" () ((variant "MethodImpls" (ConNamed (field "inOrder" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "byKey" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))) ())
(DTypeSig true "identityOf" (TyFun (TyCon "Emit") (TyCon "IdentityPlan")))
(DFunDef false "identityOf" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "identity") (arm (PCon "Ok" (PVar "identity")) () (EVar "identity")) (arm (PCon "Err" PWild) () (EApp (EVar "panic") (ELit (LString "llvm: invalid identity plan"))))))
(DTypeSig true "emitHalfWhole" (TyCon "Int"))
(DFunDef false "emitHalfWhole" () (ELit (LInt 0)))
(DTypeSig true "emitHalfPrelude" (TyCon "Int"))
(DFunDef false "emitHalfPrelude" () (ELit (LInt 1)))
(DTypeSig true "emitHalfProgram" (TyCon "Int"))
(DFunDef false "emitHalfProgram" () (ELit (LInt 2)))
(DTypeSig true "packageMode" (TyFun (TyCon "EmitInput") (TyCon "Bool")))
(DFunDef false "packageMode" ((PVar "input")) (EFieldAccess (EVar "input") "noMain"))
(DTypeSig true "libraryHalf" (TyFun (TyCon "EmitInput") (TyCon "Bool")))
(DFunDef false "libraryHalf" ((PVar "input")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "input") "emitHalf") (EVar "emitHalfPrelude")) (EApp (EVar "packageMode") (EVar "input"))) (EApp (EVar "unitLibrary") (EVar "input"))))
(DTypeSig true "toldBinding" (TyFun (TyCon "EmitInput") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "toldBinding" ((PVar "input") (PVar "name")) (EMatch (EFieldAccess (EVar "input") "unitInput") (arm (PCon "Some" (PVar "unit")) () (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "unit") "unitHidden")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "toldOrigin" (TyFun (TyCon "EmitInput") (TyFun (TyCon "SymbolOrigin") (TyCon "Bool"))))
(DFunDef false "toldOrigin" ((PVar "input") (PCon "SymbolOrigin" (PVar "binding") PWild PWild PWild)) (EApp (EApp (EVar "toldBinding") (EVar "input")) (EVar "binding")))
(DTypeSig true "unitMode" (TyFun (TyCon "EmitInput") (TyCon "Bool")))
(DFunDef false "unitMode" ((PVar "input")) (EApp (EVar "isSome") (EFieldAccess (EVar "input") "unitInput")))
(DTypeSig false "unitLibrary" (TyFun (TyCon "EmitInput") (TyCon "Bool")))
(DFunDef false "unitLibrary" ((PVar "input")) (EMatch (EFieldAccess (EVar "input") "unitInput") (arm (PCon "Some" (PVar "unit")) () (EApp (EVar "not") (EFieldAccess (EVar "unit") "unitEntry"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "withForeignRaw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "RawWorker")) (TyApp (TyCon "OrdMap") (TyCon "RawWorker")))))
(DFunDef false "withForeignRaw" ((PVar "e") (PVar "own")) (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "pickedRows") (ELam ((PVar "fn")) (ELet false PWild (EAnnot (EVar "fn") (TyCon "ForeignFn")) (EFieldAccess (EVar "fn") "ffRaw")))) (EFieldAccess (EApp (EVar "foreignFacts") (EFieldAccess (EVar "e") "input")) "ufFunctions"))) (EVar "own")))
(DTypeSig true "hiddenBind" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hiddenBind" ((PVar "e") (PVar "name")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfProgram")) (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "e") "input") "preludeBinds"))))
(DData Public "ImplGroup" () ((variant "ImplGroup" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "String")))) ())
(DData Public "OrScope" () ((variant "OrScope" (ConNamed (field "osOwners" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "osJoins" (TyApp (TyCon "List") (TyCon "OrJoin")))))) ())
(DData Public "OrJoin" () ((variant "OrJoin" (ConNamed (field "ojOwner" (TyCon "Int")) (field "ojLabel" (TyCon "String")) (field "ojNames" (TyApp (TyCon "List") (TyCon "String"))) (field "ojTys" (TyApp (TyCon "List") (TyCon "LTy"))) (field "ojEnv" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))) (field "ojBody" (TyCon "CExpr")) (field "ojEdges" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DData Public "Roster" () ((variant "Roster" (ConNamed (field "roNames" (TyApp (TyCon "List") (TyCon "String"))) (field "roSet" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "roRep" (TyCon "DiscRep"))))) ())
(DTypeSig true "isOwnClosure" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isOwnClosure" ((PVar "env") (PVar "f")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "w") PWild)) () (EBinOp "==" (EVar "w") (ELit (LString "%clos")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "tailDefineSym" (TyFun (TyCon "TailDefine") (TyCon "String")))
(DFunDef false "tailDefineSym" ((PCon "TailDefine" (PVar "sym") PWild PWild PWild)) (EVar "sym"))
(DTypeSig true "tailDefineRet" (TyFun (TyCon "TailDefine") (TyCon "RawKind")))
(DFunDef false "tailDefineRet" ((PCon "TailDefine" PWild PWild PWild (PVar "ret"))) (EVar "ret"))
(DData Public "VmRegistration" () ((variant "NoRegistration" (ConPos)) (variant "RegisterCells" (ConPos)) (variant "RegisterExports" (ConPos))) ())
