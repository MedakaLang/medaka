# META
source_lines=505
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/lower_passes.mdk - the Core passes a lowering runs after it has built
-- the program, by the consumer it lowers for, and the facts they read
-- (`PassCtx`).

import support.symbol_encoding.{encodePair}
import frontend.route.{instanceRoute, mapRoute}
import types.symbol_origins.{
  SymbolOrigins, SymbolOrigin(..), CoreSymbolOrigins(..), originKey,
  functionOrigin
}
import ir.extern_lower.{lowerExterns, saturateExternCalls}
import ir.core_walk.{patBinders, spineOf}
import ir.match_decision.{
  armCandidates, boundedDecision, carmPat, eraseByteGuard, eraseBytePat,
  treeFailSite, treeFailSiteOpt, withFailSite
}
import ir.dispatch_reach.{reachProgram}
import ir.core_opt_inline.{InlineReach(..), inlineCallsFor, inlineRound}
import ir.core_opt_devirt.{directSoleImpl}
import ir.core_opt_lift.{liftLocalFunctions}
import ir.core_opt_local_functions.{settleLocalFunctions}
import ir.core_opt_num_sites.{siteGenericInt}
import ir.core_opt_name_lambdas.{nameLocalLambdas}
import ir.core_opt_simplify.{simplifyProgram}
import ir.core_opt_static.{markStaticData}
import ir.core_opt_static_args.{specializeStaticArgs}
import ir.core_opt_wrapper.{rewrapForwards, splitWrappedFunctions}
import ir.core_region_sites.{leftRegionSites, namedRegionSites}
import ir.let_group.{nestLetGroup}
import ir.occurrence_work.{OccurrenceWork, isAtomicArg, occurrenceWork}
import ir.constructor_facts.{planConstructors, withConstructorPlan}
import ir.core_opt_unfold.{
  inlineTrivialCalls, propagateLiteralGlobals, renameCapturingLocals
}
import ir.core_specialize.{specializeDictionaries}
import ir.core_pass.{CorePass(..), PassConfig(..), PassRun(..)}
import frontend.ast.{declaredRecordFieldOrders, Decl(..), Attr(..)}
import types.route_key.{ifaceWordOf}
import ir.core_ir.{
  ifaceWordOfKey, CBind(..), CImplEntry(..), entryKey, CProgram(..),
  DeclFacts(..), EntryFact(..), LinkedRows(..), noLinkedRows, withLinkedRows
}
import frontend.desugar.{mapProg, freshBinderId}
import types.disposition.{emptyDispositionTable, ifaceSuperCount}
import types.program_facts.{ProgramFacts(..)}
import types.dispatch_keys.{
  buildCtorToType, buildIfaceDispatch, tyvarsInArgs, headTyconHead
}
import types.expr_loc.{exprStartLoc, isNoLoc}
import types.extern_source.{runtimeExternSymbol}
import list.{replicate, take, drop, range, sortBy, isSortedBy}
import support.ordmap.{omEmpty, omInsert, omLookup, omFromNames, omKeys}
import types.private_mangle.{externNamesApart, injectiveIdent, displayCtorName}
import support.util.{reverseL}
import ir.binder_stamps.{stampBinders, Lowering(..)}
import ir.call_modes.{
  etaSaturateProgram, takeTailParams, takeLambdaParams, stampCallModes,
  markTailSites
}
import ir.let_checks.{noLetCheck, patCanMiss, refoldProgram}
import ir.method_facts.{instanceReqCounts, methodResultFacts}
import ir.record_fields.{rewriteProgramRecPats}

export
emitPassCtx : PassConfig ->
  LinkedRows ->
  ProgramFacts ->
  List Decl ->
  List Decl ->
  CProgram ->
  PassCtx
emitPassCtx config linked facts sited prog (CProgram _ _ _ entries _ _) = PassCtx {
  pcFacts = facts,
  pcDecls = prog,
  pcSited = sited,
  -- An emitting lowering is untyped exactly when no elaboration published the
  -- disposition table it lowered against (`lowerProgramWith`).
  pcLowering = match facts.pfDispositions
    Some _ => TypedLowering
    None => UntypedLowering,
  pcFieldOrders = declaredRecordFieldOrders prog,
  pcNoInline = noInlineFnNames prog ++ config.noInline,
  pcWholeProgram = config.wholeProgram,
  pcInterpreted = config.interpreted,
  pcJitted = config.jitted,
  pcClosedRoots = config.closedRoots,
  pcRegionFunctions = config.regionFunctions,
  pcLinked = linked,
  pcEntries = entries,
}

-- [passes] split before the pass named [name].
export
passesUpTo : String ->
  List (CorePass PassCtx) ->
  List (CorePass PassCtx) ->
  (List (CorePass PassCtx), List (CorePass PassCtx))
passesUpTo _ [] before = (reverseL before, [])
passesUpTo name (pass :: rest) before =
  if pass.passName == name then
    (reverseL before, pass :: rest)
  else
    passesUpTo name rest (pass :: before)

-- The declaration facts an emitting lowering publishes (see `DeclFacts`): every
-- instance's `requires` count, and the super count of each of their interfaces,
-- the linked library's instances among them (`withLinkedRows`).
-- Without a published table an interface has no supers, as the emitters lay a
-- dictionary out (`llvm_emit_slots.superCountOf`).
emitDeclFacts : ProgramFacts ->
  List Decl ->
  Option CoreSymbolOrigins ->
  LinkedRows ->
  DeclFacts
emitDeclFacts facts decls symbols linked =
  let reqs = instanceReqCounts decls
  let table = optionOr emptyDispositionTable facts.pfDispositions
  -- A unit may load a slot of an interface no unit before it has an instance
  -- of, so it counts the supers of every interface declared.
  let declared =
    if isSome linked.linkedUnit then declaredIfaceWords decls else []
  let words =
    omKeys (omFromNames (map ifaceWordOfKey (omKeys reqs) ++ declared) omEmpty)
  withLinkedRows linked DeclFacts {
    factSymbolOrigins = symbols,
    factInitOrder = map (lowerInitOrders symbols) facts.pfInitOrders,
    factRequires = map (k => (k, optionOr 0 (omLookup k reqs))) (omKeys reqs),
    factSupers = map (w => (w, ifaceSuperCount w table)) words,
    factBinders = [],
    factMethodResults = methodResultFacts decls,
    factEntryOutcome = entryFact facts,
    factExterns = omEmpty,
    factManifests = facts.pfManifests,
    factLinked = noLinkedRows,
    factConstructors = None,
  }

-- The word of every interface [decls] declare.
declaredIfaceWords : List Decl -> List String
declaredIfaceWords decls = flatMap wordOf decls
  where
    wordOf (DAttrib _ d) = wordOf d
    wordOf (DInterface { name = ifaceName, ifaceOrigin = o, ... }) =
      [ifaceWordOf o ifaceName]
    wordOf _ = []

-- The carried initialisation order in Core names: each module's source names
-- through the Core functions' origins (`ModuleOrigin mid src`), keeping only the
-- names Core holds a bind for, since source DCE drops values before lowering.
-- A typechecked program always lowers with origins, so a carried order without
-- them is an internal error, never an empty order.
lowerInitOrders : Option CoreSymbolOrigins ->
  List (String, List String) ->
  List (String, List String)
lowerInitOrders None _ =
  panic "internal error: a carried initialisation order without symbol origins"
lowerInitOrders (Some symbols) orders =
  let functions = symbols.functions
  let byOrigin =
    fold
      (acc name => match omLookup name functions
        Some (origin@(ModuleOrigin _ _)) => omInsert (originKey origin) name acc
        _ => acc)
      omEmpty
      (omKeys functions)
  map
    ((mid, names) => (
      mid,
      filterMap
        (src => omLookup (originKey (ModuleOrigin mid src)) byOrigin)
        names,
    ))
    orders

entryFact : ProgramFacts -> Option EntryFact
entryFact facts =
  map
    (outcome => EntryFact {
      entryMainIsUnit = outcome.eoMainIsUnit,
      entryMainIsFloat = outcome.eoMainIsFloat,
    })
    facts.pfEntryOutcome

withDeclFacts : DeclFacts -> CProgram -> CProgram
withDeclFacts facts (CProgram groups ctorArs ctorTypes impls mctx _) =
  CProgram groups ctorArs ctorTypes impls mctx facts

cprogramSymbolOrigins : CProgram -> Option CoreSymbolOrigins
cprogramSymbolOrigins (CProgram _ _ _ _ _ facts) = facts.factSymbolOrigins

export
projectOrigins : SymbolOrigins ->
  List CBind ->
  List (String, String) ->
  List CImplEntry ->
  CoreSymbolOrigins
projectOrigins origins groups constructors impls = CoreSymbolOrigins {
  functions =
    fold
      (acc (CBind name _ _ bid) =>
        let origin = functionOrigin origins bid name
        match omLookup name acc
          Some old =>
            if old == origin then
              acc
            else
              panic "symbol origin: conflicting Core function"
          None => omInsert name origin acc)
      omEmpty
      groups,
  constructors =
    fold
      (acc (name, owner) =>
        let sourceRows =
          optionOrPanic
            "symbol origin: missing constructor owner"
            (omLookup owner origins.constructors)
        let origin =
          optionOrPanic
            "symbol origin: missing constructor"
            (omLookup name sourceRows)
        let rows = optionOr omEmpty (omLookup owner acc)
        match omLookup name rows
          Some old =>
            if old == origin then
              acc
            else
              panic "symbol origin: conflicting Core constructor"
          None => omInsert owner (omInsert name origin rows) acc)
      omEmpty
      constructors,
  impls =
    fold
      (acc entry =>
        let key = entryKey entry
        match omLookup key origins.impls
          Some mid => omInsert key mid acc
          None => acc)
      omEmpty
      impls,
}

-- What a pass list reads besides the program: the facts, the declarations as
-- given and as the site-trap rewrite left them, the lowering mode, the
-- declared field order of each record, the top-level functions a
-- `@noinline` attribute marks, and the rows of the libraries the program links.
public export data PassCtx = PassCtx {
  pcFacts : ProgramFacts,
  pcDecls : List Decl,
  pcSited : List Decl,
  pcLowering : Lowering,
  pcFieldOrders : List (String, List String),
  pcNoInline : List String,
  pcWholeProgram : Bool,
  pcInterpreted : Bool,
  pcJitted : Bool,
  pcClosedRoots : Option (List String),
  pcRegionFunctions : List String,
  pcLinked : LinkedRows,
  -- the impl entries of the program as lowered, before any pass
  pcEntries : List CImplEntry,
}

namedPass : String -> (PassCtx -> CProgram -> CProgram) -> CorePass PassCtx
namedPass passName f = CorePass { passName = passName, passRun = f }

-- A fault is an internal compiler error naming its pass.
export
programOrPanic : PassRun -> CProgram
programOrPanic run = match run.faults
  [] => run.program
  fault :: _ => panic "core pass \{fault.faultPass}: \{fault.faultMessage}"

-- The untyped and typed interpreter lowerings keep no refutable-let decision, so
-- both run this one list.
export
interpPasses : List (CorePass PassCtx)
interpPasses =
  namedPass "refold-lets" (_ p => refoldProgram noLetCheck p) :: finishPasses

-- The emitting lowering.  Order is the contract:
-- - the record-pattern rewrite precedes the refold, because `patCanMiss` reads the
--   record patterns it resolves;
-- - `finishPasses` end the list before the externs, which only add rows.
export
emitPasses : List (CorePass PassCtx)
emitPasses = emitPassesWith specializeDictionaries

export
emitPassesWith : (List String -> CProgram -> CProgram) ->
  List (CorePass PassCtx)
emitPassesWith specialize =
  [
      -- the facts are the program's from here on, so its constructor plan
      -- goes in with them
      namedPass
        "decl-facts"
        (c p =>
          withConstructorPlan
            (withDeclFacts
              (emitDeclFacts
                c.pcFacts
                c.pcSited
                (cprogramSymbolOrigins p)
                c.pcLinked)
              p)),
      -- after the declaration facts, which are the whole program's, and before
      -- every pass that rewrites a body
      namedPass "reach" (c p => closedReach c p),
      namedPass "record-patterns" (c p =>
        rewriteProgramRecPats c.pcFieldOrders p),
      namedPass
        "refold-lets"
        (_ p => refoldProgram (patCanMiss (planConstructors p)) p),
      -- before every pass on local functions, which reads a let-group
      namedPass
        "name-local-lambdas"
        (c p =>
          typedOnly
            c.pcLowering
            (nameLocalLambdas (patCanMiss (planConstructors p)))
            p),
      -- before every pass that reads how many arguments a binding takes
      namedPass "take-lambda-params" (_ p => takeLambdaParams p),
      namedPass
        "saturate-extern-calls"
        (c p => saturateExternCalls c.pcFacts c.pcDecls p),
      -- before every optimising pass, which reads how many arguments a call is
      -- short of or past its callee's own
      namedPass
        "take-tail-params"
        (c p => typedOnly c.pcLowering (takeTailParams c.pcWholeProgram) p),
      -- after the passes that settle how many arguments a binding takes, and
      -- before every pass that takes a call
      namedPass
        "named-region-sites"
        (c p => nativeRegions c (namedRegionSites c.pcRegionFunctions) p),
      -- optimization slot: passes here run before the stamps below, so eta, call
      -- modes, tail marks and binder stamps all see their output
      -- typed lowering only: the rewrite preserves meaning only when elaboration
      -- typed every node.
      -- a local function that reads its enclosing function's dictionary, and not
      -- one of its own, is specialized with that function
      namedPass "settle-local-functions" (c p =>
        typedOnly c.pcLowering settleLocalFunctions p),
      namedPass "specialize-dictionaries" (c p =>
        typedOnly c.pcLowering (specialize c.pcNoInline) p),
      namedPass "rename-capturing-locals" (c p =>
        typedOnly c.pcLowering renameCapturingLocals p),
      namedPass "inline-trivial-calls" (c p =>
        typedOnly c.pcLowering (inlineTrivialCalls c.pcNoInline) p),
      namedPass "propagate-literal-globals" (c p =>
        typedOnly c.pcLowering (propagateLiteralGlobals c.pcNoInline) p),
      namedPass "inline-small-calls" (c p =>
        typedOnly
          c.pcLowering
          (inlineCallsFor (inlineReach c) c.pcNoInline c.pcFacts.pfBinders)
          p),
      namedPass
        "simplify"
        (c p => typedOnly c.pcLowering (simplifyProgram c.pcFacts.pfBinders) p),
      -- after the first round, which leaves a function written with an
      -- interface's methods as the constructor and lambda the split reads, and
      -- before the second, which takes the wrappers
      namedPass
        "split-wrapped-functions"
        (c p => nativeOnly c (splitWrappedFunctions c.pcNoInline) p),
      -- a loop called with a known function calls a copy made for it, which
      -- the second round then reduces; a jitted backend inlines such a call
      -- itself (`PassConfig.jitted`)
      namedPass
        "specialize-static-args"
        (c p => unlessJitted c (specializeStaticArgs c.pcNoInline) p),
      -- a second round reads each callee as the first round left it, so a call
      -- of a function whose own calls were inlined is judged by that body, as
      -- GHC's simplifier iterates over unfoldings it has already simplified
      -- A jitted backend runs one round: it makes no static-argument copies for
      -- the second to reduce, and V8 inlines the other calls it would take.
      namedPass "reinline-small-calls" (c p =>
        unlessJitted
          c
          (inlineRound "r" (inlineReach c) c.pcNoInline c.pcFacts.pfBinders)
          p),
      namedPass "resimplify" (c p =>
        unlessJitted c (simplifyProgram c.pcFacts.pfBinders) p),
      namedPass "rewrap-forwards" (c p => nativeOnly c rewrapForwards p),
      -- the passes above put an extern where a local that named it stood, and
      -- that local may have been applied to fewer arguments than it takes
      namedPass "resaturate-extern-calls" (c p =>
        saturateExternCalls c.pcFacts c.pcDecls p),
      namedPass "direct-sole-impl" (c p =>
        typedOnly
          c.pcLowering
          (wholeProgramOnly c.pcWholeProgram (directSoleImpl c.pcEntries))
          p),
      namedPass
        "lift-local-functions"
        (c p => typedOnly c.pcLowering liftLocalFunctions p),
      -- after every pass that makes a function or takes a call
      namedPass
        "left-region-sites"
        (c p => nativeRegions c (leftRegionSites c.pcRegionFunctions) p),
      -- bytecode reads a trap's location from its call frames
      namedPass "site-generic-int" (c p =>
        if c.pcInterpreted then
          p
        else
          typedOnly c.pcLowering (siteGenericInt c.pcWholeProgram) p),
      namedPass "mark-static-data" (c p =>
        typedOnly c.pcLowering (q => markStaticData (planConstructors q) q) p),
    ]
    ++ finishPasses
    ++ [namedPass "lower-externs" (c p => lowerExterns c.pcFacts c.pcDecls p)]

-- Keep what a run of a closed program can use; a program with no closed roots is
-- left whole.
closedReach : PassCtx -> CProgram -> CProgram
closedReach c p = match c.pcClosedRoots
  Some roots => reachProgram roots p
  None => p

-- A pass whose result depends on the program being all of it.
wholeProgramOnly : Bool -> (CProgram -> CProgram) -> CProgram -> CProgram
wholeProgramOnly True f p = f p
wholeProgramOnly False _ p = p

typedOnly : Lowering -> (CProgram -> CProgram) -> CProgram -> CProgram
typedOnly TypedLowering f p = f p
typedOnly UntypedLowering _ p = p

-- `typedOnly`, for a pass a jitted backend does itself (`PassConfig.jitted`).
unlessJitted : PassCtx -> (CProgram -> CProgram) -> CProgram -> CProgram
unlessJitted c f p = if c.pcJitted then p else typedOnly c.pcLowering f p

-- A pass of `core_region_sites`: no backend but the native one has regions.
nativeRegions : PassCtx -> (CProgram -> CProgram) -> CProgram -> CProgram
nativeRegions c f p =
  if c.pcInterpreted || c.pcJitted then p else typedOnly c.pcLowering f p

-- A pass that makes or reads the workers of `core_opt_wrapper`.
nativeOnly : PassCtx -> (CProgram -> CProgram) -> CProgram -> CProgram
nativeOnly c f p = if wrapsFunctions c then typedOnly c.pcLowering f p else p

-- The lowering splits wrapped functions and inlines through them: a whole
-- program for the native backend, or a unit of one, whose workers have rows
-- like its other functions and whose wrappers are among the bodies it exposes.
-- A package is left as written: the VM follows a tail call of an export or of a
-- callback by the shape of the body it is in (`llvm_vm_bridge.tailsToExport`,
-- `callbackBody`), which a call inlined through a wrapper no longer has, and a
-- worker has no package row.
wrapsFunctions : PassCtx -> Bool
wrapsFunctions c =
  (c.pcWholeProgram || isSome c.pcLinked.linkedUnit)
    && not c.pcInterpreted
    && not c.pcJitted

-- The calls the inliner takes for the backend the program is lowered for.
inlineReach : PassCtx -> InlineReach
inlineReach c =
  if c.pcInterpreted then
    EverySmallCall
  else if wrapsFunctions c then
    ThroughWrappers
  else
    PayingCalls

-- The names of `emitPasses`, in order: what a dump request may name.
export
emitPassNames : List String
emitPassNames = map (p => p.passName) emitPasses

-- Call modes are stamped from the clauses the eta pass produced, so eta comes
-- first; tail marks and binder stamps read the stamped modes.
finishPasses : List (CorePass PassCtx)
finishPasses = [
  namedPass "eta-saturate" (c p => etaSaturateProgram c.pcWholeProgram p),
  namedPass "call-modes" (_ p => stampCallModes p),
  namedPass "tail-sites" (_ p => markTailSites p),
  namedPass "binder-stamps" (c p =>
    stampBinders c.pcLowering c.pcFacts.pfBinders p),
]

-- The top-level functions a `@noinline` attribute marks, by bind name.  The
-- attribute wraps the signature above a definition, or a definition written
-- without one; stacked attributes nest, so the walk looks through each layer.
export
noInlineFnNames : List Decl -> List String
noInlineFnNames [] = []
noInlineFnNames ((DAttrib attrs d) :: rest) =
  if hasNoInline attrs then
    attribTargetName d ++ noInlineFnNames rest
  else
    noInlineFnNames (d :: rest)
noInlineFnNames (_ :: rest) = noInlineFnNames rest

hasNoInline : List Attr -> Bool
hasNoInline [] = False
hasNoInline (AttrNoInline :: _) = True
hasNoInline (_ :: rest) = hasNoInline rest

attribTargetName : Decl -> List String
attribTargetName (DAttrib _ d) = attribTargetName d
attribTargetName (DTypeSig _ n _ _) = [n]
attribTargetName (DFunDef _ n _ _ _ _) = [n]
attribTargetName _ = []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "mapRoute" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigins" false) (mem "SymbolOrigin" true) (mem "CoreSymbolOrigins" true) (mem "originKey" false) (mem "functionOrigin" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "lowerExterns" false) (mem "saturateExternCalls" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false) (mem "spineOf" false))))
(DUse false (UseGroup ("ir" "match_decision") ((mem "armCandidates" false) (mem "boundedDecision" false) (mem "carmPat" false) (mem "eraseByteGuard" false) (mem "eraseBytePat" false) (mem "treeFailSite" false) (mem "treeFailSiteOpt" false) (mem "withFailSite" false))))
(DUse false (UseGroup ("ir" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "InlineReach" true) (mem "inlineCallsFor" false) (mem "inlineRound" false))))
(DUse false (UseGroup ("ir" "core_opt_devirt") ((mem "directSoleImpl" false))))
(DUse false (UseGroup ("ir" "core_opt_lift") ((mem "liftLocalFunctions" false))))
(DUse false (UseGroup ("ir" "core_opt_local_functions") ((mem "settleLocalFunctions" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "siteGenericInt" false))))
(DUse false (UseGroup ("ir" "core_opt_name_lambdas") ((mem "nameLocalLambdas" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "simplifyProgram" false))))
(DUse false (UseGroup ("ir" "core_opt_static") ((mem "markStaticData" false))))
(DUse false (UseGroup ("ir" "core_opt_static_args") ((mem "specializeStaticArgs" false))))
(DUse false (UseGroup ("ir" "core_opt_wrapper") ((mem "rewrapForwards" false) (mem "splitWrappedFunctions" false))))
(DUse false (UseGroup ("ir" "core_region_sites") ((mem "leftRegionSites" false) (mem "namedRegionSites" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "nestLetGroup" false))))
(DUse false (UseGroup ("ir" "occurrence_work") ((mem "OccurrenceWork" false) (mem "isAtomicArg" false) (mem "occurrenceWork" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "planConstructors" false) (mem "withConstructorPlan" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "inlineTrivialCalls" false) (mem "propagateLiteralGlobals" false) (mem "renameCapturingLocals" false))))
(DUse false (UseGroup ("ir" "core_specialize") ((mem "specializeDictionaries" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "CorePass" true) (mem "PassConfig" true) (mem "PassRun" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "declaredRecordFieldOrders" false) (mem "Decl" true) (mem "Attr" true))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "ifaceWordOfKey" false) (mem "CBind" true) (mem "CImplEntry" true) (mem "entryKey" false) (mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "LinkedRows" true) (mem "noLinkedRows" false) (mem "withLinkedRows" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapProg" false) (mem "freshBinderId" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "emptyDispositionTable" false) (mem "ifaceSuperCount" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false) (mem "buildIfaceDispatch" false) (mem "tyvarsInArgs" false) (mem "headTyconHead" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "exprStartLoc" false) (mem "isNoLoc" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "take" false) (mem "drop" false) (mem "range" false) (mem "sortBy" false) (mem "isSortedBy" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "externNamesApart" false) (mem "injectiveIdent" false) (mem "displayCtorName" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("ir" "binder_stamps") ((mem "stampBinders" false) (mem "Lowering" true))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "etaSaturateProgram" false) (mem "takeTailParams" false) (mem "takeLambdaParams" false) (mem "stampCallModes" false) (mem "markTailSites" false))))
(DUse false (UseGroup ("ir" "let_checks") ((mem "noLetCheck" false) (mem "patCanMiss" false) (mem "refoldProgram" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "instanceReqCounts" false) (mem "methodResultFacts" false))))
(DUse false (UseGroup ("ir" "record_fields") ((mem "rewriteProgramRecPats" false))))
(DTypeSig true "emitPassCtx" (TyFun (TyCon "PassConfig") (TyFun (TyCon "LinkedRows") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "PassCtx"))))))))
(DFunDef false "emitPassCtx" ((PVar "config") (PVar "linked") (PVar "facts") (PVar "sited") (PVar "prog") (PCon "CProgram" PWild PWild PWild (PVar "entries") PWild PWild)) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "sited")) (fa "pcLowering" (EMatch (EFieldAccess (EVar "facts") "pfDispositions") (arm (PCon "Some" PWild) () (EVar "TypedLowering")) (arm (PCon "None") () (EVar "UntypedLowering")))) (fa "pcFieldOrders" (EApp (EVar "declaredRecordFieldOrders") (EVar "prog"))) (fa "pcNoInline" (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "prog")) (EFieldAccess (EVar "config") "noInline"))) (fa "pcWholeProgram" (EFieldAccess (EVar "config") "wholeProgram")) (fa "pcInterpreted" (EFieldAccess (EVar "config") "interpreted")) (fa "pcJitted" (EFieldAccess (EVar "config") "jitted")) (fa "pcClosedRoots" (EFieldAccess (EVar "config") "closedRoots")) (fa "pcRegionFunctions" (EFieldAccess (EVar "config") "regionFunctions")) (fa "pcLinked" (EVar "linked")) (fa "pcEntries" (EVar "entries")))))
(DTypeSig true "passesUpTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))))))
(DFunDef false "passesUpTo" (PWild (PList) (PVar "before")) (ETuple (EApp (EVar "reverseL") (EVar "before")) (EListLit)))
(DFunDef false "passesUpTo" ((PVar "name") (PCons (PVar "pass") (PVar "rest")) (PVar "before")) (EIf (EBinOp "==" (EFieldAccess (EVar "pass") "passName") (EVar "name")) (ETuple (EApp (EVar "reverseL") (EVar "before")) (EBinOp "::" (EVar "pass") (EVar "rest"))) (EApp (EApp (EApp (EVar "passesUpTo") (EVar "name")) (EVar "rest")) (EBinOp "::" (EVar "pass") (EVar "before")))))
(DTypeSig false "emitDeclFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins")) (TyFun (TyCon "LinkedRows") (TyCon "DeclFacts"))))))
(DFunDef false "emitDeclFacts" ((PVar "facts") (PVar "decls") (PVar "symbols") (PVar "linked")) (EBlock (DoLet false false (PVar "reqs") (EApp (EVar "instanceReqCounts") (EVar "decls"))) (DoLet false false (PVar "table") (EApp (EApp (EVar "optionOr") (EVar "emptyDispositionTable")) (EFieldAccess (EVar "facts") "pfDispositions"))) (DoLet false false (PVar "declared") (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit")) (EApp (EVar "declaredIfaceWords") (EVar "decls")) (EListLit))) (DoLet false false (PVar "words") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "ifaceWordOfKey")) (EApp (EVar "omKeys") (EVar "reqs"))) (EVar "declared"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "withLinkedRows") (EVar "linked")) (ERecordCreate "DeclFacts" ((fa "factSymbolOrigins" (EVar "symbols")) (fa "factInitOrder" (EApp (EApp (EVar "map") (EApp (EVar "lowerInitOrders") (EVar "symbols"))) (EFieldAccess (EVar "facts") "pfInitOrders"))) (fa "factRequires" (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "reqs")))))) (EApp (EVar "omKeys") (EVar "reqs")))) (fa "factSupers" (EApp (EApp (EVar "map") (ELam ((PVar "w")) (ETuple (EVar "w") (EApp (EApp (EVar "ifaceSuperCount") (EVar "w")) (EVar "table"))))) (EVar "words"))) (fa "factBinders" (EListLit)) (fa "factMethodResults" (EApp (EVar "methodResultFacts") (EVar "decls"))) (fa "factEntryOutcome" (EApp (EVar "entryFact") (EVar "facts"))) (fa "factExterns" (EVar "omEmpty")) (fa "factManifests" (EFieldAccess (EVar "facts") "pfManifests")) (fa "factLinked" (EVar "noLinkedRows")) (fa "factConstructors" (EVar "None"))))))))
(DTypeSig false "declaredIfaceWords" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredIfaceWords" ((PVar "decls")) (ELetGroup ((lgb "wordOf" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "wordOf") (EVar "d"))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o"))) true)) (EListLit (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName")))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "flatMap") (EVar "wordOf")) (EVar "decls"))))
(DTypeSig false "lowerInitOrders" (TyFun (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "lowerInitOrders" ((PCon "None") PWild) (EApp (EVar "panic") (ELit (LString "internal error: a carried initialisation order without symbol origins"))))
(DFunDef false "lowerInitOrders" ((PCon "Some" (PVar "symbols")) (PVar "orders")) (EBlock (DoLet false false (PVar "functions") (EFieldAccess (EVar "symbols") "functions")) (DoLet false false (PVar "byOrigin") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "functions")) (arm (PCon "Some" (PAs "origin" (PCon "ModuleOrigin" PWild PWild))) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "originKey") (EVar "origin"))) (EVar "name")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "omKeys") (EVar "functions")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "names"))) (ETuple (EVar "mid") (EApp (EApp (EVar "filterMap") (ELam ((PVar "src")) (EApp (EApp (EVar "omLookup") (EApp (EVar "originKey") (EApp (EApp (EVar "ModuleOrigin") (EVar "mid")) (EVar "src")))) (EVar "byOrigin")))) (EVar "names"))))) (EVar "orders")))))
(DTypeSig false "entryFact" (TyFun (TyCon "ProgramFacts") (TyApp (TyCon "Option") (TyCon "EntryFact"))))
(DFunDef false "entryFact" ((PVar "facts")) (EApp (EApp (EVar "map") (ELam ((PVar "outcome")) (ERecordCreate "EntryFact" ((fa "entryMainIsUnit" (EFieldAccess (EVar "outcome") "eoMainIsUnit")) (fa "entryMainIsFloat" (EFieldAccess (EVar "outcome") "eoMainIsFloat")))))) (EFieldAccess (EVar "facts") "pfEntryOutcome")))
(DTypeSig false "withDeclFacts" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "withDeclFacts" ((PVar "facts") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "cprogramSymbolOrigins" (TyFun (TyCon "CProgram") (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins"))))
(DFunDef false "cprogramSymbolOrigins" ((PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts"))) (EFieldAccess (EVar "facts") "factSymbolOrigins"))
(DTypeSig true "projectOrigins" (TyFun (TyCon "SymbolOrigins") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "CoreSymbolOrigins"))))))
(DFunDef false "projectOrigins" ((PVar "origins") (PVar "groups") (PVar "constructors") (PVar "impls")) (ERecordCreate "CoreSymbolOrigins" ((fa "functions" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") PWild PWild (PVar "bid"))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EVar "functionOrigin") (EVar "origins")) (EVar "bid")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting Core function"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "groups"))) (fa "constructors" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "owner"))) (EBlock (DoLet false false (PVar "sourceRows") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "symbol origin: missing constructor owner"))) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors")))) (DoLet false false (PVar "origin") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "symbol origin: missing constructor"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "sourceRows")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "acc")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting Core constructor"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "rows"))) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "constructors"))) (fa "impls" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "entry")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EVar "entry"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "origins") "impls")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "mid")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "impls"))))))
(DData Public "PassCtx" () ((variant "PassCtx" (ConNamed (field "pcFacts" (TyCon "ProgramFacts")) (field "pcDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "pcSited" (TyApp (TyCon "List") (TyCon "Decl"))) (field "pcLowering" (TyCon "Lowering")) (field "pcFieldOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "pcNoInline" (TyApp (TyCon "List") (TyCon "String"))) (field "pcWholeProgram" (TyCon "Bool")) (field "pcInterpreted" (TyCon "Bool")) (field "pcJitted" (TyCon "Bool")) (field "pcClosedRoots" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "pcRegionFunctions" (TyApp (TyCon "List") (TyCon "String"))) (field "pcLinked" (TyCon "LinkedRows")) (field "pcEntries" (TyApp (TyCon "List") (TyCon "CImplEntry")))))) ())
(DTypeSig false "namedPass" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PassCtx") (TyFun (TyCon "CProgram") (TyCon "CProgram"))) (TyApp (TyCon "CorePass") (TyCon "PassCtx")))))
(DFunDef false "namedPass" ((PVar "passName") (PVar "f")) (ERecordCreate "CorePass" ((fa "passName" (EVar "passName")) (fa "passRun" (EVar "f")))))
(DTypeSig true "programOrPanic" (TyFun (TyCon "PassRun") (TyCon "CProgram")))
(DFunDef false "programOrPanic" ((PVar "run")) (EMatch (EFieldAccess (EVar "run") "faults") (arm (PList) () (EFieldAccess (EVar "run") "program")) (arm (PCons (PVar "fault") PWild) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "core pass ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultPass"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultMessage"))) (ELit (LString "")))))))
(DTypeSig true "interpPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "interpPasses" () (EBinOp "::" (EApp (EApp (EVar "namedPass") (ELit (LString "refold-lets"))) (ELam (PWild (PVar "p")) (EApp (EApp (EVar "refoldProgram") (EVar "noLetCheck")) (EVar "p")))) (EVar "finishPasses")))
(DTypeSig true "emitPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "emitPasses" () (EApp (EVar "emitPassesWith") (EVar "specializeDictionaries")))
(DTypeSig true "emitPassesWith" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))) (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx")))))
(DFunDef false "emitPassesWith" ((PVar "specialize")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "decl-facts"))) (ELam ((PVar "c") (PVar "p")) (EApp (EVar "withConstructorPlan") (EApp (EApp (EVar "withDeclFacts") (EApp (EApp (EApp (EApp (EVar "emitDeclFacts") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcSited")) (EApp (EVar "cprogramSymbolOrigins") (EVar "p"))) (EFieldAccess (EVar "c") "pcLinked"))) (EVar "p"))))) (EApp (EApp (EVar "namedPass") (ELit (LString "reach"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "closedReach") (EVar "c")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "record-patterns"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "rewriteProgramRecPats") (EFieldAccess (EVar "c") "pcFieldOrders")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "refold-lets"))) (ELam (PWild (PVar "p")) (EApp (EApp (EVar "refoldProgram") (EApp (EVar "patCanMiss") (EApp (EVar "planConstructors") (EVar "p")))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "name-local-lambdas"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "nameLocalLambdas") (EApp (EVar "patCanMiss") (EApp (EVar "planConstructors") (EVar "p"))))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "take-lambda-params"))) (ELam (PWild (PVar "p")) (EApp (EVar "takeLambdaParams") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "saturate-extern-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "saturateExternCalls") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "take-tail-params"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "takeTailParams") (EFieldAccess (EVar "c") "pcWholeProgram"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "named-region-sites"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeRegions") (EVar "c")) (EApp (EVar "namedRegionSites") (EFieldAccess (EVar "c") "pcRegionFunctions"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "settle-local-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "settleLocalFunctions")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "specialize-dictionaries"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "specialize") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "rename-capturing-locals"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "renameCapturingLocals")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "inline-trivial-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "inlineTrivialCalls") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "propagate-literal-globals"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "propagateLiteralGlobals") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "inline-small-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EApp (EApp (EVar "inlineCallsFor") (EApp (EVar "inlineReach") (EVar "c"))) (EFieldAccess (EVar "c") "pcNoInline")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "simplify"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "simplifyProgram") (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "split-wrapped-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeOnly") (EVar "c")) (EApp (EVar "splitWrappedFunctions") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "specialize-static-args"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EVar "specializeStaticArgs") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "reinline-small-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "inlineRound") (ELit (LString "r"))) (EApp (EVar "inlineReach") (EVar "c"))) (EFieldAccess (EVar "c") "pcNoInline")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "resimplify"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EVar "simplifyProgram") (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "rewrap-forwards"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeOnly") (EVar "c")) (EVar "rewrapForwards")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "resaturate-extern-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "saturateExternCalls") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "direct-sole-impl"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EApp (EVar "wholeProgramOnly") (EFieldAccess (EVar "c") "pcWholeProgram")) (EApp (EVar "directSoleImpl") (EFieldAccess (EVar "c") "pcEntries")))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "lift-local-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "liftLocalFunctions")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "left-region-sites"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeRegions") (EVar "c")) (EApp (EVar "leftRegionSites") (EFieldAccess (EVar "c") "pcRegionFunctions"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "site-generic-int"))) (ELam ((PVar "c") (PVar "p")) (EIf (EFieldAccess (EVar "c") "pcInterpreted") (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "siteGenericInt") (EFieldAccess (EVar "c") "pcWholeProgram"))) (EVar "p"))))) (EApp (EApp (EVar "namedPass") (ELit (LString "mark-static-data"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (ELam ((PVar "q")) (EApp (EApp (EVar "markStaticData") (EApp (EVar "planConstructors") (EVar "q"))) (EVar "q")))) (EVar "p"))))) (EVar "finishPasses")) (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "lower-externs"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "lowerExterns") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))))))
(DTypeSig false "closedReach" (TyFun (TyCon "PassCtx") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "closedReach" ((PVar "c") (PVar "p")) (EMatch (EFieldAccess (EVar "c") "pcClosedRoots") (arm (PCon "Some" (PVar "roots")) () (EApp (EApp (EVar "reachProgram") (EVar "roots")) (EVar "p"))) (arm (PCon "None") () (EVar "p"))))
(DTypeSig false "wholeProgramOnly" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "wholeProgramOnly" ((PCon "True") (PVar "f") (PVar "p")) (EApp (EVar "f") (EVar "p")))
(DFunDef false "wholeProgramOnly" ((PCon "False") PWild (PVar "p")) (EVar "p"))
(DTypeSig false "typedOnly" (TyFun (TyCon "Lowering") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "typedOnly" ((PCon "TypedLowering") (PVar "f") (PVar "p")) (EApp (EVar "f") (EVar "p")))
(DFunDef false "typedOnly" ((PCon "UntypedLowering") PWild (PVar "p")) (EVar "p"))
(DTypeSig false "unlessJitted" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "unlessJitted" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EFieldAccess (EVar "c") "pcJitted") (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p"))))
(DTypeSig false "nativeRegions" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "nativeRegions" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EBinOp "||" (EFieldAccess (EVar "c") "pcInterpreted") (EFieldAccess (EVar "c") "pcJitted")) (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p"))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "nativeOnly" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EApp (EVar "wrapsFunctions") (EVar "c")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p")) (EVar "p")))
(DTypeSig false "wrapsFunctions" (TyFun (TyCon "PassCtx") (TyCon "Bool")))
(DFunDef false "wrapsFunctions" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EFieldAccess (EVar "c") "pcWholeProgram") (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "c") "pcLinked") "linkedUnit"))) (EApp (EVar "not") (EFieldAccess (EVar "c") "pcInterpreted"))) (EApp (EVar "not") (EFieldAccess (EVar "c") "pcJitted"))))
(DTypeSig false "inlineReach" (TyFun (TyCon "PassCtx") (TyCon "InlineReach")))
(DFunDef false "inlineReach" ((PVar "c")) (EIf (EFieldAccess (EVar "c") "pcInterpreted") (EVar "EverySmallCall") (EIf (EApp (EVar "wrapsFunctions") (EVar "c")) (EVar "ThroughWrappers") (EVar "PayingCalls"))))
(DTypeSig true "emitPassNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "emitPassNames" () (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "passName"))) (EVar "emitPasses")))
(DTypeSig false "finishPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "finishPasses" () (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "eta-saturate"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "etaSaturateProgram") (EFieldAccess (EVar "c") "pcWholeProgram")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "call-modes"))) (ELam (PWild (PVar "p")) (EApp (EVar "stampCallModes") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "tail-sites"))) (ELam (PWild (PVar "p")) (EApp (EVar "markTailSites") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "binder-stamps"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "stampBinders") (EFieldAccess (EVar "c") "pcLowering")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders")) (EVar "p"))))))
(DTypeSig true "noInlineFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "noInlineFnNames" ((PList)) (EListLit))
(DFunDef false "noInlineFnNames" ((PCons (PCon "DAttrib" (PVar "attrs") (PVar "d")) (PVar "rest"))) (EIf (EApp (EVar "hasNoInline") (EVar "attrs")) (EBinOp "++" (EApp (EVar "attribTargetName") (EVar "d")) (EApp (EVar "noInlineFnNames") (EVar "rest"))) (EApp (EVar "noInlineFnNames") (EBinOp "::" (EVar "d") (EVar "rest")))))
(DFunDef false "noInlineFnNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "noInlineFnNames") (EVar "rest")))
(DTypeSig false "hasNoInline" (TyFun (TyApp (TyCon "List") (TyCon "Attr")) (TyCon "Bool")))
(DFunDef false "hasNoInline" ((PList)) (EVar "False"))
(DFunDef false "hasNoInline" ((PCons (PCon "AttrNoInline") PWild)) (EVar "True"))
(DFunDef false "hasNoInline" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasNoInline") (EVar "rest")))
(DTypeSig false "attribTargetName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "attribTargetName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "attribTargetName") (EVar "d")))
(DFunDef false "attribTargetName" ((PCon "DTypeSig" PWild (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "attribTargetName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "attribTargetName" (PWild) (EListLit))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "mapRoute" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigins" false) (mem "SymbolOrigin" true) (mem "CoreSymbolOrigins" true) (mem "originKey" false) (mem "functionOrigin" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "lowerExterns" false) (mem "saturateExternCalls" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false) (mem "spineOf" false))))
(DUse false (UseGroup ("ir" "match_decision") ((mem "armCandidates" false) (mem "boundedDecision" false) (mem "carmPat" false) (mem "eraseByteGuard" false) (mem "eraseBytePat" false) (mem "treeFailSite" false) (mem "treeFailSiteOpt" false) (mem "withFailSite" false))))
(DUse false (UseGroup ("ir" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "InlineReach" true) (mem "inlineCallsFor" false) (mem "inlineRound" false))))
(DUse false (UseGroup ("ir" "core_opt_devirt") ((mem "directSoleImpl" false))))
(DUse false (UseGroup ("ir" "core_opt_lift") ((mem "liftLocalFunctions" false))))
(DUse false (UseGroup ("ir" "core_opt_local_functions") ((mem "settleLocalFunctions" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "siteGenericInt" false))))
(DUse false (UseGroup ("ir" "core_opt_name_lambdas") ((mem "nameLocalLambdas" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "simplifyProgram" false))))
(DUse false (UseGroup ("ir" "core_opt_static") ((mem "markStaticData" false))))
(DUse false (UseGroup ("ir" "core_opt_static_args") ((mem "specializeStaticArgs" false))))
(DUse false (UseGroup ("ir" "core_opt_wrapper") ((mem "rewrapForwards" false) (mem "splitWrappedFunctions" false))))
(DUse false (UseGroup ("ir" "core_region_sites") ((mem "leftRegionSites" false) (mem "namedRegionSites" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "nestLetGroup" false))))
(DUse false (UseGroup ("ir" "occurrence_work") ((mem "OccurrenceWork" false) (mem "isAtomicArg" false) (mem "occurrenceWork" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "planConstructors" false) (mem "withConstructorPlan" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "inlineTrivialCalls" false) (mem "propagateLiteralGlobals" false) (mem "renameCapturingLocals" false))))
(DUse false (UseGroup ("ir" "core_specialize") ((mem "specializeDictionaries" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "CorePass" true) (mem "PassConfig" true) (mem "PassRun" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "declaredRecordFieldOrders" false) (mem "Decl" true) (mem "Attr" true))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "ifaceWordOfKey" false) (mem "CBind" true) (mem "CImplEntry" true) (mem "entryKey" false) (mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "LinkedRows" true) (mem "noLinkedRows" false) (mem "withLinkedRows" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapProg" false) (mem "freshBinderId" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "emptyDispositionTable" false) (mem "ifaceSuperCount" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false) (mem "buildIfaceDispatch" false) (mem "tyvarsInArgs" false) (mem "headTyconHead" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "exprStartLoc" false) (mem "isNoLoc" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "take" false) (mem "drop" false) (mem "range" false) (mem "sortBy" false) (mem "isSortedBy" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "externNamesApart" false) (mem "injectiveIdent" false) (mem "displayCtorName" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("ir" "binder_stamps") ((mem "stampBinders" false) (mem "Lowering" true))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "etaSaturateProgram" false) (mem "takeTailParams" false) (mem "takeLambdaParams" false) (mem "stampCallModes" false) (mem "markTailSites" false))))
(DUse false (UseGroup ("ir" "let_checks") ((mem "noLetCheck" false) (mem "patCanMiss" false) (mem "refoldProgram" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "instanceReqCounts" false) (mem "methodResultFacts" false))))
(DUse false (UseGroup ("ir" "record_fields") ((mem "rewriteProgramRecPats" false))))
(DTypeSig true "emitPassCtx" (TyFun (TyCon "PassConfig") (TyFun (TyCon "LinkedRows") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "PassCtx"))))))))
(DFunDef false "emitPassCtx" ((PVar "config") (PVar "linked") (PVar "facts") (PVar "sited") (PVar "prog") (PCon "CProgram" PWild PWild PWild (PVar "entries") PWild PWild)) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "sited")) (fa "pcLowering" (EMatch (EFieldAccess (EVar "facts") "pfDispositions") (arm (PCon "Some" PWild) () (EVar "TypedLowering")) (arm (PCon "None") () (EVar "UntypedLowering")))) (fa "pcFieldOrders" (EApp (EVar "declaredRecordFieldOrders") (EVar "prog"))) (fa "pcNoInline" (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "prog")) (EFieldAccess (EVar "config") "noInline"))) (fa "pcWholeProgram" (EFieldAccess (EVar "config") "wholeProgram")) (fa "pcInterpreted" (EFieldAccess (EVar "config") "interpreted")) (fa "pcJitted" (EFieldAccess (EVar "config") "jitted")) (fa "pcClosedRoots" (EFieldAccess (EVar "config") "closedRoots")) (fa "pcRegionFunctions" (EFieldAccess (EVar "config") "regionFunctions")) (fa "pcLinked" (EVar "linked")) (fa "pcEntries" (EVar "entries")))))
(DTypeSig true "passesUpTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))))))
(DFunDef false "passesUpTo" (PWild (PList) (PVar "before")) (ETuple (EApp (EVar "reverseL") (EVar "before")) (EListLit)))
(DFunDef false "passesUpTo" ((PVar "name") (PCons (PVar "pass") (PVar "rest")) (PVar "before")) (EIf (EBinOp "==" (EFieldAccess (EVar "pass") "passName") (EVar "name")) (ETuple (EApp (EVar "reverseL") (EVar "before")) (EBinOp "::" (EVar "pass") (EVar "rest"))) (EApp (EApp (EApp (EVar "passesUpTo") (EVar "name")) (EVar "rest")) (EBinOp "::" (EVar "pass") (EVar "before")))))
(DTypeSig false "emitDeclFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins")) (TyFun (TyCon "LinkedRows") (TyCon "DeclFacts"))))))
(DFunDef false "emitDeclFacts" ((PVar "facts") (PVar "decls") (PVar "symbols") (PVar "linked")) (EBlock (DoLet false false (PVar "reqs") (EApp (EVar "instanceReqCounts") (EVar "decls"))) (DoLet false false (PVar "table") (EApp (EApp (EVar "optionOr") (EVar "emptyDispositionTable")) (EFieldAccess (EVar "facts") "pfDispositions"))) (DoLet false false (PVar "declared") (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit")) (EApp (EVar "declaredIfaceWords") (EVar "decls")) (EListLit))) (DoLet false false (PVar "words") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "ifaceWordOfKey")) (EApp (EVar "omKeys") (EVar "reqs"))) (EVar "declared"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "withLinkedRows") (EVar "linked")) (ERecordCreate "DeclFacts" ((fa "factSymbolOrigins" (EVar "symbols")) (fa "factInitOrder" (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerInitOrders") (EVar "symbols"))) (EFieldAccess (EVar "facts") "pfInitOrders"))) (fa "factRequires" (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "reqs")))))) (EApp (EVar "omKeys") (EVar "reqs")))) (fa "factSupers" (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (ETuple (EVar "w") (EApp (EApp (EVar "ifaceSuperCount") (EVar "w")) (EVar "table"))))) (EVar "words"))) (fa "factBinders" (EListLit)) (fa "factMethodResults" (EApp (EVar "methodResultFacts") (EVar "decls"))) (fa "factEntryOutcome" (EApp (EVar "entryFact") (EVar "facts"))) (fa "factExterns" (EVar "omEmpty")) (fa "factManifests" (EFieldAccess (EVar "facts") "pfManifests")) (fa "factLinked" (EVar "noLinkedRows")) (fa "factConstructors" (EVar "None"))))))))
(DTypeSig false "declaredIfaceWords" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredIfaceWords" ((PVar "decls")) (ELetGroup ((lgb "wordOf" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "wordOf") (EVar "d"))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o"))) true)) (EListLit (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName")))) (clause (PWild) (EListLit)))) (EApp (EApp (EDictApp "flatMap") (EVar "wordOf")) (EVar "decls"))))
(DTypeSig false "lowerInitOrders" (TyFun (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "lowerInitOrders" ((PCon "None") PWild) (EApp (EVar "panic") (ELit (LString "internal error: a carried initialisation order without symbol origins"))))
(DFunDef false "lowerInitOrders" ((PCon "Some" (PVar "symbols")) (PVar "orders")) (EBlock (DoLet false false (PVar "functions") (EFieldAccess (EVar "symbols") "functions")) (DoLet false false (PVar "byOrigin") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "functions")) (arm (PCon "Some" (PAs "origin" (PCon "ModuleOrigin" PWild PWild))) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "originKey") (EVar "origin"))) (EVar "name")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "omKeys") (EVar "functions")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "names"))) (ETuple (EVar "mid") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "src")) (EApp (EApp (EVar "omLookup") (EApp (EVar "originKey") (EApp (EApp (EVar "ModuleOrigin") (EVar "mid")) (EVar "src")))) (EVar "byOrigin")))) (EVar "names"))))) (EVar "orders")))))
(DTypeSig false "entryFact" (TyFun (TyCon "ProgramFacts") (TyApp (TyCon "Option") (TyCon "EntryFact"))))
(DFunDef false "entryFact" ((PVar "facts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "outcome")) (ERecordCreate "EntryFact" ((fa "entryMainIsUnit" (EFieldAccess (EVar "outcome") "eoMainIsUnit")) (fa "entryMainIsFloat" (EFieldAccess (EVar "outcome") "eoMainIsFloat")))))) (EFieldAccess (EVar "facts") "pfEntryOutcome")))
(DTypeSig false "withDeclFacts" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "withDeclFacts" ((PVar "facts") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "cprogramSymbolOrigins" (TyFun (TyCon "CProgram") (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins"))))
(DFunDef false "cprogramSymbolOrigins" ((PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts"))) (EFieldAccess (EVar "facts") "factSymbolOrigins"))
(DTypeSig true "projectOrigins" (TyFun (TyCon "SymbolOrigins") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "CoreSymbolOrigins"))))))
(DFunDef false "projectOrigins" ((PVar "origins") (PVar "groups") (PVar "constructors") (PVar "impls")) (ERecordCreate "CoreSymbolOrigins" ((fa "functions" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") PWild PWild (PVar "bid"))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EVar "functionOrigin") (EVar "origins")) (EVar "bid")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting Core function"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "groups"))) (fa "constructors" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "owner"))) (EBlock (DoLet false false (PVar "sourceRows") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "symbol origin: missing constructor owner"))) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors")))) (DoLet false false (PVar "origin") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "symbol origin: missing constructor"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "sourceRows")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "acc")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting Core constructor"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "rows"))) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "constructors"))) (fa "impls" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "entry")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EVar "entry"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "origins") "impls")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "mid")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "impls"))))))
(DData Public "PassCtx" () ((variant "PassCtx" (ConNamed (field "pcFacts" (TyCon "ProgramFacts")) (field "pcDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "pcSited" (TyApp (TyCon "List") (TyCon "Decl"))) (field "pcLowering" (TyCon "Lowering")) (field "pcFieldOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "pcNoInline" (TyApp (TyCon "List") (TyCon "String"))) (field "pcWholeProgram" (TyCon "Bool")) (field "pcInterpreted" (TyCon "Bool")) (field "pcJitted" (TyCon "Bool")) (field "pcClosedRoots" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "pcRegionFunctions" (TyApp (TyCon "List") (TyCon "String"))) (field "pcLinked" (TyCon "LinkedRows")) (field "pcEntries" (TyApp (TyCon "List") (TyCon "CImplEntry")))))) ())
(DTypeSig false "namedPass" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PassCtx") (TyFun (TyCon "CProgram") (TyCon "CProgram"))) (TyApp (TyCon "CorePass") (TyCon "PassCtx")))))
(DFunDef false "namedPass" ((PVar "passName") (PVar "f")) (ERecordCreate "CorePass" ((fa "passName" (EVar "passName")) (fa "passRun" (EVar "f")))))
(DTypeSig true "programOrPanic" (TyFun (TyCon "PassRun") (TyCon "CProgram")))
(DFunDef false "programOrPanic" ((PVar "run")) (EMatch (EFieldAccess (EVar "run") "faults") (arm (PList) () (EFieldAccess (EVar "run") "program")) (arm (PCons (PVar "fault") PWild) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "core pass ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultPass"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultMessage"))) (ELit (LString "")))))))
(DTypeSig true "interpPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "interpPasses" () (EBinOp "::" (EApp (EApp (EVar "namedPass") (ELit (LString "refold-lets"))) (ELam (PWild (PVar "p")) (EApp (EApp (EVar "refoldProgram") (EVar "noLetCheck")) (EVar "p")))) (EVar "finishPasses")))
(DTypeSig true "emitPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "emitPasses" () (EApp (EVar "emitPassesWith") (EVar "specializeDictionaries")))
(DTypeSig true "emitPassesWith" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))) (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx")))))
(DFunDef false "emitPassesWith" ((PVar "specialize")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "decl-facts"))) (ELam ((PVar "c") (PVar "p")) (EApp (EVar "withConstructorPlan") (EApp (EApp (EVar "withDeclFacts") (EApp (EApp (EApp (EApp (EVar "emitDeclFacts") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcSited")) (EApp (EVar "cprogramSymbolOrigins") (EVar "p"))) (EFieldAccess (EVar "c") "pcLinked"))) (EVar "p"))))) (EApp (EApp (EVar "namedPass") (ELit (LString "reach"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "closedReach") (EVar "c")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "record-patterns"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "rewriteProgramRecPats") (EFieldAccess (EVar "c") "pcFieldOrders")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "refold-lets"))) (ELam (PWild (PVar "p")) (EApp (EApp (EVar "refoldProgram") (EApp (EVar "patCanMiss") (EApp (EVar "planConstructors") (EVar "p")))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "name-local-lambdas"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "nameLocalLambdas") (EApp (EVar "patCanMiss") (EApp (EVar "planConstructors") (EVar "p"))))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "take-lambda-params"))) (ELam (PWild (PVar "p")) (EApp (EVar "takeLambdaParams") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "saturate-extern-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "saturateExternCalls") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "take-tail-params"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "takeTailParams") (EFieldAccess (EVar "c") "pcWholeProgram"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "named-region-sites"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeRegions") (EVar "c")) (EApp (EVar "namedRegionSites") (EFieldAccess (EVar "c") "pcRegionFunctions"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "settle-local-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "settleLocalFunctions")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "specialize-dictionaries"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "specialize") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "rename-capturing-locals"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "renameCapturingLocals")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "inline-trivial-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "inlineTrivialCalls") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "propagate-literal-globals"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "propagateLiteralGlobals") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "inline-small-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EApp (EApp (EVar "inlineCallsFor") (EApp (EVar "inlineReach") (EVar "c"))) (EFieldAccess (EVar "c") "pcNoInline")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "simplify"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "simplifyProgram") (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "split-wrapped-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeOnly") (EVar "c")) (EApp (EVar "splitWrappedFunctions") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "specialize-static-args"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EVar "specializeStaticArgs") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "reinline-small-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EApp (EApp (EApp (EVar "inlineRound") (ELit (LString "r"))) (EApp (EVar "inlineReach") (EVar "c"))) (EFieldAccess (EVar "c") "pcNoInline")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "resimplify"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EVar "simplifyProgram") (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "rewrap-forwards"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeOnly") (EVar "c")) (EVar "rewrapForwards")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "resaturate-extern-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "saturateExternCalls") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "direct-sole-impl"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EApp (EVar "wholeProgramOnly") (EFieldAccess (EVar "c") "pcWholeProgram")) (EApp (EVar "directSoleImpl") (EFieldAccess (EVar "c") "pcEntries")))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "lift-local-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "liftLocalFunctions")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "left-region-sites"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeRegions") (EVar "c")) (EApp (EVar "leftRegionSites") (EFieldAccess (EVar "c") "pcRegionFunctions"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "site-generic-int"))) (ELam ((PVar "c") (PVar "p")) (EIf (EFieldAccess (EVar "c") "pcInterpreted") (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "siteGenericInt") (EFieldAccess (EVar "c") "pcWholeProgram"))) (EVar "p"))))) (EApp (EApp (EVar "namedPass") (ELit (LString "mark-static-data"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (ELam ((PVar "q")) (EApp (EApp (EVar "markStaticData") (EApp (EVar "planConstructors") (EVar "q"))) (EVar "q")))) (EVar "p"))))) (EVar "finishPasses")) (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "lower-externs"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "lowerExterns") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))))))
(DTypeSig false "closedReach" (TyFun (TyCon "PassCtx") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "closedReach" ((PVar "c") (PVar "p")) (EMatch (EFieldAccess (EVar "c") "pcClosedRoots") (arm (PCon "Some" (PVar "roots")) () (EApp (EApp (EVar "reachProgram") (EVar "roots")) (EVar "p"))) (arm (PCon "None") () (EVar "p"))))
(DTypeSig false "wholeProgramOnly" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "wholeProgramOnly" ((PCon "True") (PVar "f") (PVar "p")) (EApp (EVar "f") (EVar "p")))
(DFunDef false "wholeProgramOnly" ((PCon "False") PWild (PVar "p")) (EVar "p"))
(DTypeSig false "typedOnly" (TyFun (TyCon "Lowering") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "typedOnly" ((PCon "TypedLowering") (PVar "f") (PVar "p")) (EApp (EVar "f") (EVar "p")))
(DFunDef false "typedOnly" ((PCon "UntypedLowering") PWild (PVar "p")) (EVar "p"))
(DTypeSig false "unlessJitted" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "unlessJitted" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EFieldAccess (EVar "c") "pcJitted") (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p"))))
(DTypeSig false "nativeRegions" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "nativeRegions" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EBinOp "||" (EFieldAccess (EVar "c") "pcInterpreted") (EFieldAccess (EVar "c") "pcJitted")) (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p"))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "nativeOnly" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EApp (EVar "wrapsFunctions") (EVar "c")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p")) (EVar "p")))
(DTypeSig false "wrapsFunctions" (TyFun (TyCon "PassCtx") (TyCon "Bool")))
(DFunDef false "wrapsFunctions" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EFieldAccess (EVar "c") "pcWholeProgram") (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "c") "pcLinked") "linkedUnit"))) (EApp (EVar "not") (EFieldAccess (EVar "c") "pcInterpreted"))) (EApp (EVar "not") (EFieldAccess (EVar "c") "pcJitted"))))
(DTypeSig false "inlineReach" (TyFun (TyCon "PassCtx") (TyCon "InlineReach")))
(DFunDef false "inlineReach" ((PVar "c")) (EIf (EFieldAccess (EVar "c") "pcInterpreted") (EVar "EverySmallCall") (EIf (EApp (EVar "wrapsFunctions") (EVar "c")) (EVar "ThroughWrappers") (EVar "PayingCalls"))))
(DTypeSig true "emitPassNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "emitPassNames" () (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "passName"))) (EVar "emitPasses")))
(DTypeSig false "finishPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "finishPasses" () (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "eta-saturate"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "etaSaturateProgram") (EFieldAccess (EVar "c") "pcWholeProgram")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "call-modes"))) (ELam (PWild (PVar "p")) (EApp (EVar "stampCallModes") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "tail-sites"))) (ELam (PWild (PVar "p")) (EApp (EVar "markTailSites") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "binder-stamps"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "stampBinders") (EFieldAccess (EVar "c") "pcLowering")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders")) (EVar "p"))))))
(DTypeSig true "noInlineFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "noInlineFnNames" ((PList)) (EListLit))
(DFunDef false "noInlineFnNames" ((PCons (PCon "DAttrib" (PVar "attrs") (PVar "d")) (PVar "rest"))) (EIf (EApp (EVar "hasNoInline") (EVar "attrs")) (EBinOp "++" (EApp (EVar "attribTargetName") (EVar "d")) (EApp (EVar "noInlineFnNames") (EVar "rest"))) (EApp (EVar "noInlineFnNames") (EBinOp "::" (EVar "d") (EVar "rest")))))
(DFunDef false "noInlineFnNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "noInlineFnNames") (EVar "rest")))
(DTypeSig false "hasNoInline" (TyFun (TyApp (TyCon "List") (TyCon "Attr")) (TyCon "Bool")))
(DFunDef false "hasNoInline" ((PList)) (EVar "False"))
(DFunDef false "hasNoInline" ((PCons (PCon "AttrNoInline") PWild)) (EVar "True"))
(DFunDef false "hasNoInline" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasNoInline") (EVar "rest")))
(DTypeSig false "attribTargetName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "attribTargetName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "attribTargetName") (EVar "d")))
(DFunDef false "attribTargetName" ((PCon "DTypeSig" PWild (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "attribTargetName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "attribTargetName" (PWild) (EListLit))
