# META
source_lines=1100
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.*
import backend.bc_native_exports.{
  partitionNativeBindings, reserveNativeReference, NativeSelection(..)
}
import backend.bc_emit_dicts.{
  Apply(..), Operands(..), emitConstrained, emitMethod, noOperands
}
import backend.bc_emit_impls.{reserveImplFrames, reserveDictionaryTables}
import backend.bc_emit_extern.{reserveRuntimeExterns}
import backend.bc_emit_globals.{
  reserveGlobalValues, emitInitializer, emitProgramInitializer
}
import backend.bc_emit_bindings.{emitRecursiveValue, emitGroupValues}
import backend.bc_emit_match.{emitDecision, emitOrdered}
import backend.bc_emit_pattern.{emitPattern, emitParameter, patternCanFail}
import backend.bc_emit_data.{
  reserveConstructors, reserveProgramConstructors, constructorFunction,
  constructorInfo, consFunction
}
import backend.bc_emit_prim.{
  ScalarOp(..), binaryFramed, unaryFramed, appendFramed
}
import types.runtime_types.{addBinderRow}
import backend.bc_emit_range.{emitListRange, emitArrayRange}
import backend.bc_emit_trmc.{
  listLoopCandidates, supportsListFrame, emitListTail
}
import backend.trmc_analysis.{SelfRef}
import backend.bc_frames.{
  FramedNode, FramedClause, FunctionFrame, FrameRead, FrameAccess(..),
  SlotBinding, Capture, ChildRole(..), BindingSite(..), layoutFunction
}
import backend.bc_asm.{AsmItem(..), AsmOperand(..), assemble}
import backend.bc_object.{BytecodeObject(..), FunctionCode(..), Reference(..)}
import backend.bc_isa.{isaVersion}
import backend.bc_validate.{validateObject}
import backend.runtime_layout.{abiVersion, siteFileShift, siteFileBits}
import backend.emit_plan.{EmitPlan}
import backend.package_identity.{packSite}
import backend.emit_target.{Backend(..)}
import backend.core_validate.{
  validateForEmission, coreDefectMessage, renderExternRefusal
}
import types.capability_manifest.{ManifestRequirement}
import frontend.ast.{Pat(..), Lit(..), Loc(..)}
import frontend.runtime_constructors.{RuntimeCtorId(..), namedRuntimeCtor}
import ir.core_ir.{
  CProgram(..), CBind(..), CClause(..), CExpr(..), CStmt(..), CField(..),
  CallSite(..), CallMode(..), originModule, DeclFacts, siteSentinelName,
  LinkedInstance(..), isRuntimeBoundHead, runtimeBoundKind
}
import set as Labels
import map as M
import list.{filterMap, reverse, zip}
import support.symbol_encoding.{encodePair}
import support.util.{fallthroughName, preludeModuleId}
import support.ordmap.{omFromNames, omEmpty}

child : FunctionEmit -> FramedNode -> ChildRole -> Result EmitFault FramedNode
child output node wanted = go node.children
  where
    go [] = failure output "missing framed child"
    go ((role, value) :: rest) = if role == wanted then Ok value else go rest

emitChild : EmitState ->
  FunctionEmit ->
  FramedNode ->
  ChildRole ->
  Result EmitFault Unit
emitChild state output node role = do
  value <- child output node role
  emitExpr state output value

rawAccess : FunctionEmit -> FrameAccess -> Result EmitFault Unit
rawAccess output (LocalSlot slot) = Ok (instruction output 1 [slot])
rawAccess output (CaptureSlot slot) = Ok (instruction output 96 [slot])
rawAccess output (GlobalName _) =
  failure output "a capture cannot name an unresolved global"

emitRead : EmitState -> FunctionEmit -> FrameRead -> Result EmitFault Unit
emitRead state output read = match read.access
  GlobalName name => emitGlobalRead state output name
  access => do
    rawAccess output access
    Ok (if read.cell then instruction output 9 [])

emitGlobalRead : EmitState -> FunctionEmit -> String -> Result EmitFault Unit
emitGlobalRead state output name = match M.get name !state.runtimeConstants
  Some (opcode, operands) => Ok (instruction output opcode operands)
  None => emitOrdinaryGlobal state output name

emitOrdinaryGlobal : EmitState ->
  FunctionEmit ->
  String ->
  Result EmitFault Unit
emitOrdinaryGlobal state output name = match M.get name !state.globalValues
  Some index => Ok (instruction output 5 [index])
  None => match M.get name !state.globals
    Some (index, _) => Ok (instruction output 7 [index, 0])
    None => match constructorInfo state name
      Some (constant, 0) => Ok (instruction output 11 [constant, 0])
      Some (constant, arity) => do
        index <- constructorFunction state name constant arity
        Ok (instruction output 7 [index, 0])
      None => match namedRuntimeCtor name
        Some RuntimeTrue => emitBool state output True
        Some RuntimeFalse => emitBool state output False
        Some RuntimeNil => Ok (instruction output 14 [])
        Some RuntimeCons => do
          index <- consFunction state
          Ok (instruction output 7 [index, 0])
        _ => failure output ("unresolved global: " ++ name)

emitBool : EmitState -> FunctionEmit -> Bool -> Result EmitFault Unit
emitBool state output value = do
  index <- literal state (LBool value)
  Ok (instruction output 0 [index])

emitMany : EmitState ->
  FunctionEmit ->
  List (ChildRole, FramedNode) ->
  Result EmitFault Unit
emitMany state = emitManyWith (emitExpr state)

emitManyWith : (FunctionEmit -> FramedNode -> Result EmitFault Unit) ->
  FunctionEmit ->
  List (ChildRole, FramedNode) ->
  Result EmitFault Unit
emitManyWith emit output = go output.stackBase
  where
    go _ [] = Ok ()
    go base ((_, value) :: rest) = do
      emit { output | stackBase = base } value
      go (base + 1) rest

emitCaptures : FunctionEmit -> List Capture -> Result EmitFault Unit
emitCaptures output = go
  where
    go [] = Ok ()
    go (capture :: rest) = do
      rawAccess output (capture : Capture).source
      go rest

storePattern : EmitState ->
  FunctionEmit ->
  Pat ->
  List SlotBinding ->
  Result EmitFault Unit
storePattern state output pattern bindings = do
  let failed = freshLabel output
  emitPattern state output pattern bindings failed
  if patternCanFail pattern then
    let done = freshLabel output
    write output (Emit 19 [LabelTarget done])
    write output (Label failed)
    instruction output 28 [0]
    Ok (write output (Label done))
  else
    Ok ()

patternBindings : FunctionEmit ->
  FramedNode ->
  Result EmitFault (List SlotBinding)
patternBindings output node = match node.bindings
  [(PatternSite, bindings)] => Ok bindings
  _ => failure output "missing let-pattern frame bindings"

emitLet : EmitState ->
  FunctionEmit ->
  FramedNode ->
  Pat ->
  Result EmitFault Unit
emitLet state output node pattern = do
  emitChild state output node LetRhs
  bindings <- patternBindings output node
  storePattern state output pattern bindings
  emitChild state output node LetBody

emitIf : EmitState -> FunctionEmit -> FramedNode -> Result EmitFault Unit
emitIf state output node = do
  emitChild state output node Condition
  let no = freshLabel output
  let done = freshLabel output
  let _ = write output (Emit 20 [LabelTarget no])
  emitChild state output node ThenBranch
  let _ = write output (Emit 19 [LabelTarget done])
  let _ = write output (Label no)
  emitChild state output node ElseBranch
  Ok (write output (Label done))

emitClosure : EmitState ->
  FunctionEmit ->
  FunctionFrame ->
  Result EmitFault Unit
emitClosure state output frame = do
  index <- frameIndex state output.unit.owner frame.identity
  emitCaptures output frame.captures
  Ok (instruction output 7 [index, length frame.captures])

emitLambda : EmitState -> FunctionEmit -> FramedNode -> Result EmitFault Unit
emitLambda state output node = match node.functions
  [(0, frame)] => emitClosure state output frame
  _ => failure output "missing lambda frame"

boundOpcode : String -> Bool -> Int
boundOpcode name tail = match (runtimeBoundKind name, tail)
  (Some 3, False) => 117
  (Some 3, True) => 118
  (Some 2, False) => 115
  (Some 2, True) => 116
  (Some 1, False) => 102
  (Some 1, True) => 104
  (_, False) => 101
  (_, True) => 103

emitCall : EmitState ->
  FunctionEmit ->
  FramedNode ->
  CallSite ->
  Result EmitFault Unit
emitCall state output node (CallSite mode requestedTail loc) = do
  let tail = requestedTail && output.allowTailCalls
  head <- child output node AppHead
  let args = filter ((role, _) => role /= AppHead) node.children
  match head.source
    CVar name _ if isRuntimeBoundHead name =>
      if length args /= 2 then
        failure output "file bound requires a grant and thunk"
      else do
        emitMany state output args
        Ok (instruction output (boundOpcode name tail) [])
    CMethod name evidence =>
      emitMethod
        (emitRead state output)
        state
        output
        head
        name
        evidence
        (callOperands (emitExpr state) output args)
        (callApply state output loc tail)
    CDict _ routes =>
      emitConstrained
        (emitRead state output)
        state
        output
        head
        routes
        (callOperands (emitArgumentOf state (globalCallee head)) output args)
        (callApply state output loc tail)
    _ => emitOrdinaryCall state output head args mode tail loc

callApply : EmitState -> FunctionEmit -> Loc -> Bool -> Apply
callApply state output loc tail =
  Apply
    (emitDynamicCall state output loc tail)
    (Some (emitExactCall state output loc tail))

-- The exact call of function reference [index] with [count] operands.
emitExactCall : EmitState -> FunctionEmit -> Loc -> Bool -> Int -> Int -> Unit
emitExactCall state output loc tail index count =
  let site = sourceSite state loc
  if site == 0 then
    instruction output (if tail then 33 else 29) [index, count]
  else
    instruction output (if tail then 112 else 111) [index, count, site]

-- Unsited calls in compiler-generated wrappers inherit their enclosing call.
emitDynamicCall : EmitState -> FunctionEmit -> Loc -> Bool -> Int -> Unit
emitDynamicCall state output loc tail count =
  let site = sourceSite state loc
  if site == 0 then
    instruction output (if tail then 34 else 32) [count]
  else
    instruction output (if tail then 110 else 109) [count, site]

callOperands : (FunctionEmit -> FramedNode -> Result EmitFault Unit) ->
  FunctionEmit ->
  List (ChildRole, FramedNode) ->
  Operands
callOperands emit output args = Operands {
  count = length args,
  push =
    beneath =>
      emitManyWith emit { output | stackBase = output.stackBase + beneath } args,
}

globalCallee : FramedNode -> Option String
globalCallee head = match head.reads
  callee :: _ => match callee.access
    GlobalName name => Some name
    _ => None
  [] => None

-- A site argument of a call the native half answers is packed; the VM's own
-- externs and bytecode-held twins read an index into the object's sites.
emitArgumentOf : EmitState ->
  Option String ->
  FunctionEmit ->
  FramedNode ->
  Result EmitFault Unit
emitArgumentOf state callee =
  match andThen callee (name => M.get name !state.nativeSites)
    Some pack => emitPackedArgument state pack
    None => emitExpr state

emitOrdinaryCall : EmitState ->
  FunctionEmit ->
  FramedNode ->
  List (ChildRole, FramedNode) ->
  CallMode ->
  Bool ->
  Loc ->
  Result EmitFault Unit
emitOrdinaryCall state output head args mode tail loc =
  match builtInPlace state head (length args)
    Some (opcode, operands) => do
      emitMany state output args
      Ok (instruction output opcode operands)
    None => emitFunctionCall state output head args mode tail loc

-- The instruction that builds the value of [head] applied to [count] operands,
-- when [head] is a constructor of exactly that many fields: the instruction its
-- wrapper function runs, without the call.  The name is resolved as
-- `emitOrdinaryGlobal` resolves it, and no function shares a constructor's
-- name, so an entry of `globals` under it is that constructor's wrapper.
builtInPlace : EmitState -> FramedNode -> Int -> Option (Int, List Int)
builtInPlace state head count = match (head.source, head.reads)
  (CVar _ _, [read]) => match read.access
    GlobalName name if count > 0
      && not (M.has name !state.runtimeConstants)
      && not
        (M.has name !state.globalValues) => match constructorInfo state name
      Some (constant, arity) =>
        if arity == count then Some (11, [constant, arity]) else None
      None => match namedRuntimeCtor name
        Some RuntimeCons if count == 2 => Some (13, [])
        _ => None
    _ => None
  _ => None

emitFunctionCall : EmitState ->
  FunctionEmit ->
  FramedNode ->
  List (ChildRole, FramedNode) ->
  CallMode ->
  Bool ->
  Loc ->
  Result EmitFault Unit
emitFunctionCall state output head args mode tail loc =
  let count = length args
  let direct = match (head.source, head.reads)
    (CVar _ _, [read]) => match read.access
      GlobalName name => match M.get name !state.globals
        Some (target@(_, arity)) if arity > 0 => Some (name, target)
        _ => None
      _ => None
    _ => None
  let emitArgs = emitManyWith (emitArgumentOf state (map fst direct))
  -- Runtime wrappers are reserved after Core call classification. Their closed
  -- frame supplies exact arity even when Core left the call dynamic.
  let resolvedMode = match (direct, mode)
    (Some (_, (_, arity)), CallDynamic) if count == arity => CallExact
    _ => mode
  let directCall =
    opcode located index =>
      let site = sourceSite state loc
      let operands = [index, count]
      if site == 0 then
        instruction output opcode operands
      else
        instruction output located (operands ++ [site])
  let indexRead = match (direct, args)
    (Some (name, (_, 3)), [(_, site), array, index]) if name
      == coreArrayIndexAt =>
      map (at => (at, [array, index])) (indexReadSite state site)
    _ => None
  match (indexRead, direct, resolvedMode)
    (Some (site, operands), _, _) => do
      emitMany state output operands
      Ok (instruction output 114 [site])
    (_, Some (_, (index, arity)), CallExact) => do
      emitArgs output args
      match M.get index !state.inlineOpcodes
        Some (opcode, operands) if arity == count =>
          Ok (instruction output opcode operands)
        _ =>
          Ok
            (directCall
              (if tail then 33 else 29)
              (if tail then 112 else 111)
              index)
    (_, Some (_, (index, _)), CallPartial _) => do
      emitArgs output args
      Ok (instruction output 30 [index, count])
    (_, Some (_, (index, _)), CallOver _) if not tail => do
      emitArgs output args
      Ok (directCall 31 113 index)
    _ => do
      emitExpr state output head
      emitArgs { output | stackBase = output.stackBase + 1 } args
      Ok (emitDynamicCall state output loc tail count)

-- The prelude's `Array` read twin, as a linked program names it.
coreArrayIndexAt : String
coreArrayIndexAt = encodePair preludeModuleId "arrayIndexAt"

-- The VM site an `arrayIndexAt` call's site argument names, when it is the site
-- sentinel.  Any other argument, such as the literal 0 the `Index` impl passes,
-- keeps the call: with no site the abort takes its location from the calls
-- around it, and running the read in place removes one of them.
indexReadSite : EmitState -> FramedNode -> Option Int
indexReadSite state node = match node.source
  CApp (CVar name _) [CLit (LString file), CLit (LInt line), CLit (LInt column), CLit (LInt endLine), CLit (LInt endColumn)] _ if name
    == siteSentinelName =>
    Some (sourceSite state (Loc file line column endLine endColumn))
  _ => None

emitPackedArgument : EmitState ->
  (Loc -> Int) ->
  FunctionEmit ->
  FramedNode ->
  Result EmitFault Unit
emitPackedArgument state pack output node = match node.source
  CApp (CVar name _) [CLit (LString file), CLit (LInt line), CLit (LInt column), CLit (LInt endLine), CLit (LInt endColumn)] site if name
    == siteSentinelName => emitSiteSentinel state output node site (_ =>
    pack (Loc file line column endLine endColumn))
  _ => emitExpr state output node

consValues : FunctionEmit -> Int -> Unit
consValues output count =
  if count > 0 then
    instruction output 13 []
    consValues output (count - 1)

emitBlock : EmitState ->
  FunctionEmit ->
  FramedNode ->
  List CStmt ->
  Result EmitFault Unit
emitBlock state output node = start
  where
    start statements = go 0 statements node.children node.bindings
    unit () = do
      index <- literal state LUnit
      Ok (instruction output 0 [index])
    go _ [] [] [] = unit ()
    go i (statement :: rest) ((StatementValue j, value) :: children) ((StatementSite k, bindings) :: moreBindings) =
      if i /= j || i /= k then
        failure output "misordered block frame"
      else do
        match statement
          CSLet True pattern _ =>
            emitRecursiveValue
              (emitExpr state { output | stackBase = output.stackBase + 1 })
              output
              pattern
              bindings
              value
          _ => emitExpr state output value
        match statement
          CSExpr _ =>
            if isEmpty rest then
              Ok ()
            else
              instruction output 3 []
              go (i + 1) rest children moreBindings
          CSLet recursive pattern _ => do
            if recursive then
              Ok ()
            else
              storePattern state output pattern bindings
            go (i + 1) rest children moreBindings
          CSAssign _ _ => match bindings
            [binding] =>
              instruction output 2 [binding.slot]
              go (i + 1) rest children moreBindings
            _ => failure output "missing assignment frame binding"
    go _ _ _ _ = failure output "incomplete block frame"

emitRecord : EmitState ->
  FunctionEmit ->
  FramedNode ->
  String ->
  List CField ->
  Result EmitFault Unit
emitRecord state output node name fields = match M.get name !state.constructors
  Some (constant, arity) if arity == length fields => do
    emitMany state output node.children
    Ok (instruction output 11 [constant, arity])
  _ => failure output "record has no matching constructor metadata"

saveUpdates : EmitState ->
  FunctionEmit ->
  List CField ->
  List (ChildRole, FramedNode) ->
  Result EmitFault (List (Int, Int))
saveUpdates state output = go
  where
    go [] [] = Ok []
    go ((CField _ ordinal _) :: fields) ((FieldValue _, value) :: children) = do
      emitExpr state output value
      let slot = freshSlot output
      let _ = instruction output 2 [slot]
      rest <- go fields children
      Ok ((ordinal, slot) :: rest)
    go _ _ = failure output "record update frame disagrees with fields"

rebuildFields : FunctionEmit -> Int -> Int -> M.Map Int Int -> Unit
rebuildFields output base arity updates = go 0
  where
    go ordinal =
      if ordinal < arity then
        match M.get ordinal updates
          Some slot => instruction output 1 [slot]
          None =>
            instruction output 1 [base]
            instruction output 16 [ordinal]
        go (ordinal + 1)

emitUpdate : EmitState ->
  FunctionEmit ->
  FramedNode ->
  String ->
  List CField ->
  Bool ->
  Result EmitFault Unit
emitUpdate state output node name fields variant =
  match M.get name !state.constructors
    Some (constant, arity) if all
      ((CField _ ordinal _) => ordinal >= 0 && ordinal < arity)
      fields => do
      emitChild state output node Receiver
      let base = freshSlot output
      let _ = instruction output 2 [base]
      updates <- saveUpdates
        state
        output
        fields
        (filter ((role, _) => role /= Receiver) node.children)
      let _ =
        if variant then
          instruction output 1 [base]
          instruction output 18 [constant, 0]
          instruction output 3 []
      let _ = rebuildFields output base arity (M.fromList updates)
      Ok (instruction output 11 [constant, arity])
    _ => failure output "update has no matching constructor metadata"

-- The immutable target follows only the forms in the Core guard-chain walk.
-- Match failure remains a trap; nested functions and group initializers own
-- their own continuation scope.
guardScope : FunctionEmit -> CExpr -> FunctionEmit
guardScope output (CVar _ _ | CApp _ _ _ | CIf _ _ _ | CLet _ _ _ _ | CLetGroup _ _ | CBlock _ | CDecision _ _ _) =
  output
guardScope output (CLit _ | CLam _ _ | CMatch _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
  { output | fallthroughTarget = None }
guardScope output (CStatic e) = guardScope output e

dropPending : FunctionEmit -> Int -> Unit
dropPending output count =
  if count > 0 then
    instruction output 3 []
    dropPending output (count - 1)

emitFallthrough : FunctionEmit -> Result EmitFault Unit
emitFallthrough output = Ok (match output.fallthroughTarget
  Some target =>
    dropPending output output.stackBase
    write output (Emit 19 [LabelTarget target])
  None => instruction output 27 [0])

emitSentinelCall : EmitState ->
  FunctionEmit ->
  FramedNode ->
  CallSite ->
  Result EmitFault Unit
emitSentinelCall state output node site = do
  head <- child output node AppHead
  match head.reads
    [read] if read.access == GlobalName fallthroughName
      && not (M.has fallthroughName !state.globals) => emitFallthrough output
    _ => emitCall state output node site

-- [value] is lazy: a sentinel the program shadows is an ordinary call and must
-- not register a site or demand a file id.
emitSiteSentinel : EmitState ->
  FunctionEmit ->
  FramedNode ->
  CallSite ->
  (Unit -> Int) ->
  Result EmitFault Unit
emitSiteSentinel state output node site value = do
  head <- child output node AppHead
  match head.reads
    [read] if read.access == GlobalName siteSentinelName
      && not (M.has siteSentinelName !state.globals)
      && not (M.has siteSentinelName !state.globalValues)
      && not (M.has siteSentinelName !state.runtimeConstants) => do
      constant <- literal state (LInt (value ()))
      Ok (instruction output 0 [constant])
    _ => emitCall state output node site

emitExpr : EmitState -> FunctionEmit -> FramedNode -> Result EmitFault Unit
emitExpr state output node =
  emitFramed state (guardScope output node.source) node

emitFramed : EmitState -> FunctionEmit -> FramedNode -> Result EmitFault Unit
emitFramed state output node = match node.source
  CLit value => do
    index <- literal state value
    Ok (instruction output 0 [index])
  CVar _ _ => match node.reads
    [read] => emitRead state output read
    _ => failure output "variable has no unique framed read"
  CApp (CVar name _) [CLit LUnit] site if name == fallthroughName =>
    emitSentinelCall state output node site
  CApp (CVar name _) [CLit (LString file), CLit (LInt line), CLit (LInt column), CLit (LInt endLine), CLit (LInt endColumn)] site if name
    == siteSentinelName => emitSiteSentinel state output node site (_ =>
    sourceSite state (Loc file line column endLine endColumn))
  CApp _ _ site => emitCall state output node site
  CLam _ _ => emitLambda state output node
  CLet False pattern _ _ => emitLet state output node pattern
  CLet True pattern _ _ => do
    value <- child output node LetRhs
    bindings <- patternBindings output node
    emitRecursiveValue
      (emitExpr state { output | stackBase = output.stackBase + 1 })
      output
      pattern
      bindings
      value
    emitChild state output node LetBody
  CLetGroup binds _ => do
    emitGroupValues
      (emitExpr state { output |
        fallthroughTarget = None,
        stackBase = output.stackBase + 1,
      })
      (emitClosure state output)
      output
      node
      binds
    emitChild state output node LetBody
  CIf _ _ _ => emitIf state output node
  CTuple values => do
    emitMany state output node.children
    Ok (instruction output 12 [length values])
  CList values => do
    emitMany state output node.children
    let _ = instruction output 14 []
    Ok (consValues output (length values))
  CArray values => do
    emitMany state output node.children
    Ok (instruction output 15 [length values])
  CMatch _ arms => do
    emitChild state output node Scrutinee
    emitOrdered (emitExpr state output) state output node arms
  CDecision _ arms tree => do
    emitChild state output node Scrutinee
    emitDecision (emitExpr state output) state output node arms tree
  CBinPrim "::" _ _ _ _ => do
    emitChild state output node LeftOperand
    emitChild state output node RightOperand
    Ok (instruction output 13 [])
  CBinPrim "++" _ _ tag _ => do
    leftNode <- child output node LeftOperand
    rightNode <- child output node RightOperand
    match leftNode.source
      -- `[a, b] ++ r` is `a :: b :: r`. The sequence instruction walks both
      -- operands before it appends, which makes `[x] ++ acc` in a loop cost
      -- the length of `acc` each time.
      CList (_ :: _) => do
        emitMany state output leftNode.children
        emitExpr state output rightNode
        Ok (consValues output (length leftNode.children))
      _ => do
        (opcode, operands) <- appendFramed state tag leftNode rightNode
        emitChild state output node LeftOperand
        emitChild state output node RightOperand
        Ok (instruction output opcode operands)
  CBinPrim op _ _ tag site => do
    leftNode <- child output node LeftOperand
    rightNode <- child output node RightOperand
    (ScalarOp opcode kind checked) <- binaryFramed
      state
      op
      tag
      leftNode
      rightNode
    emitChild state output node LeftOperand
    emitChild state output node RightOperand
    let operands = if checked then [kind, sourceSite state site] else [kind]
    Ok (instruction output opcode operands)
  CUnOp op _ tag loc => do
    valueNode <- child output node UnaryOperand
    (opcode, operands) <- unaryFramed state op tag valueNode
    emitChild state output node UnaryOperand
    let located = match operands
      [kind, _] => [kind, sourceSite state loc]
      _ => operands
    Ok (instruction output opcode located)
  CRecord name fields => emitRecord state output node name fields
  CFieldAccess _ "value" "" ordinal if ordinal == -1 => do
    emitChild state output node Receiver
    Ok (instruction output 9 [])
  CFieldAccess _ _ name ordinal => match M.get name !state.constructors
    Some (_, arity) if ordinal >= 0 && ordinal < arity => do
      emitChild state output node Receiver
      Ok (instruction output 16 [ordinal])
    _ => failure output "field has no matching record metadata"
  CRecordUpdate name _ fields => emitUpdate state output node name fields False
  CVariantUpdate name _ fields => emitUpdate state output node name fields True
  CRangeList _ _ inclusive => do
    emitChild state output node RangeStart
    emitChild state output node RangeEnd
    emitListRange state output inclusive
  CRangeArray _ _ inclusive => do
    emitChild state output node RangeStart
    emitChild state output node RangeEnd
    emitArrayRange state output inclusive
  CBlock statements => emitBlock state output node statements
  CMethod name evidence =>
    emitMethod
      (emitRead state output)
      state
      output
      node
      name
      evidence
      noOperands
      (valueApply output)
  CDict _ routes =>
    emitConstrained
      (emitRead state output)
      state
      output
      node
      routes
      noOperands
      (valueApply output)
  CStatic _ => failure output "static marker survived framing"

-- A method or constrained function standing as a value is applied to its
-- dictionaries alone, which leaves a partial application.
valueApply : FunctionEmit -> Apply
valueApply output = Apply (count => instruction output 32 [count]) None

parameters : EmitState ->
  FunctionEmit ->
  Int ->
  List Pat ->
  List (List SlotBinding) ->
  Result EmitFault Unit
parameters state output failed patterns bindings = go 0 (zip patterns bindings)
  where
    go _ [] = Ok ()
    go slot ((pattern, names) :: rest) = do
      emitParameter state output slot pattern names failed
      go (slot + 1) rest

emitClause : (FunctionEmit -> FramedNode -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  Int ->
  FramedClause ->
  Result EmitFault Unit
emitClause emitBody state output failed clause =
  let (CClause patterns _) = clause.source
  do
    parameters state output failed patterns clause.parameters
    emitBody { output | fallthroughTarget = Some failed } clause.body
    Ok (instruction output 35 [])

targetsLabel : Int -> List AsmItem -> Bool
targetsLabel target = any (item => match item
  Emit _ operands => any (== LabelTarget target) operands
  Label _ => False)

emitClauses : (FunctionEmit -> FramedNode -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  List FramedClause ->
  Result EmitFault Unit
emitClauses emitBody state output = go
  where
    go [] = Ok (instruction output 27 [sourceSite state output.unit.frame.site])
    go [clause] = do
      let failed = freshLabel output
      emitClause emitBody state output failed clause
      let (CClause patterns _) = clause.source
      let _ =
        if any patternCanFail patterns || targetsLabel failed !output.code then
          write output (Label failed)
          instruction output 27 [sourceSite state output.unit.frame.site]
      Ok ()
    go (clause :: rest) = do
      let failed = freshLabel output
      emitClause emitBody state output failed clause
      let _ = write output (Label failed)
      go rest

emitListUnit : EmitState -> FunctionEmit -> SelfRef -> Result EmitFault Unit
emitListUnit state output self = do
  let builder = freshSlot output
  let loop = freshLabel output
  let _ = instruction output 105 []
  let _ = instruction output 2 [builder]
  let _ = write output (Label loop)
  emitClauses
    (out node =>
      emitListTail
        (emitExpr state)
        state
        { out | allowTailCalls = False }
        self
        builder
        loop
        node)
    state
    output
    output.unit.frame.clauses

-- The buffer is newest first. When a forward jump lands directly on RETURN,
-- its arm can return the value already on the operand stack.
functionCodeOrder : List AsmItem -> List AsmItem
functionCodeOrder items = go items False empty []
  where
    go [] _ _ code = code
    go ((item@(Label label)) :: rest) returning targets code =
      let next = if returning then Labels.insert label targets else targets
      go rest returning next (item :: code)
    go ((item@(Emit 19 [LabelTarget target])) :: rest) _ targets code =
      if Labels.has target targets then
        go rest True targets (Emit 35 [] :: code)
      else
        go rest False targets (item :: code)
    go ((item@(Emit 35 [])) :: rest) _ targets code =
      go rest True targets (item :: code)
    go (item :: rest) _ targets code = go rest False targets (item :: code)

emitUnit : EmitState ->
  M.Map String SelfRef ->
  FunctionUnit ->
  Result EmitFault Unit
emitUnit state candidates unit =
  let output = newFunction unit
  do
    match M.get unit.name candidates
      Some self if supportsListFrame self unit.frame =>
        emitListUnit state output self
      _ => emitClauses (emitExpr state) state output unit.frame.clauses
    assembled <- match assemble (functionCodeOrder !output.code) []
      Err fault => failure output (display fault)
      Ok result => Ok result
    let code =
      FunctionCode
        unit.name
        unit.frame.argumentCount
        !output.nextSlot
        (length unit.frame.captures)
        assembled.code
    Ok (state.functions := M.insert unit.index code !state.functions)

reserveTop : Bool ->
  EmitState ->
  String ->
  DeclFacts ->
  List CBind ->
  Result EmitFault Unit
reserveTop whole state moduleName facts = go
  where
    go [] = Ok ()
    go ((CBind name clauses loc binder) :: rest) =
      let owner = originModule facts name
      if not whole && owner /= "" && owner /= moduleName then
        Err (EmitFault name "cross-module emission is not supported yet")
      else if M.has name !state.globals then
        Err (EmitFault name "duplicate function name")
      else do
        frame <- match layoutFunction loc clauses
          Err faults => Err (EmitFault name (display faults))
          Ok frame => Ok frame
        index <- reserveFrame state name frame
        let _ =
          state.globals :=
            M.insert name (index, frame.argumentCount) !state.globals
        let _ = state.globalBinders := M.insert name binder !state.globalBinders
        go rest

emitUnits : EmitState ->
  M.Map String SelfRef ->
  List FunctionUnit ->
  Result EmitFault Unit
emitUnits state candidates = go
  where
    go [] = Ok ()
    go (unit :: rest) = do
      mapErr
        ((EmitFault origin message) =>
          EmitFault (unit : FunctionUnit).name "\{origin}: \{message}")
        (emitUnit state candidates unit)
      go rest

-- No partial object escapes: shared Core/Plan checks precede emission, and
-- structural bytecode validation follows it. Unsupported Core remains explicit.
export
emitObject : ManifestRequirement ->
  String ->
  CProgram ->
  EmitPlan ->
  Result EmitFault BytecodeObject
emitObject requirement moduleName =
  emitObjectWith
    False
    PackedStarts
    (byName moduleName [])
    []
    requirement
    moduleName

-- A closed program owns every supplied definition in one artifact. Its local
-- type names retain canonical source owners; no imported BCO is linked here.
export
emitProgramObject : ManifestRequirement ->
  String ->
  CProgram ->
  EmitPlan ->
  Result EmitFault BytecodeObject
emitProgramObject requirement moduleName =
  emitObjectWith
    True
    PackedStarts
    (byName moduleName [])
    []
    requirement
    moduleName

-- A package built before full ranges expects packed file, line and column words.
public export data NativeSiteEncoding = PackedStarts | ObjectRanges

-- `importedKeys` are the instance keys whose dictionaries the native half
-- owns: they get no impl frames and are linked by reference.
export
emitProgramObjectWithNatives : NativeSiteEncoding ->
  List String ->
  List String ->
  ManifestRequirement ->
  String ->
  CProgram ->
  EmitPlan ->
  Result EmitFault BytecodeObject
emitProgramObjectWithNatives sites nativeNames importedKeys requirement moduleName =
  emitObjectWith
    True
    sites
    (byName moduleName nativeNames)
    importedKeys
    requirement
    moduleName

-- A closed program that links the library its `DeclFacts.factLinked` rows
-- describe: [natives] are the library functions and values it calls by
-- reference (`linkedNativeSelections`), and every linked instance's dictionary
-- is imported. The program holds no binding or impl entry of the library.
export
emitProgramObjectLinked : NativeSiteEncoding ->
  List NativeSelection ->
  ManifestRequirement ->
  String ->
  CProgram ->
  EmitPlan ->
  Result EmitFault BytecodeObject
emitProgramObjectLinked sites natives requirement moduleName (cp@(CProgram _ _ _ _ _ facts)) =
  emitObjectWith
    True
    sites
    (_ binds => Ok (binds, natives))
    (map ((i : LinkedInstance) => i.liKey) facts.factLinked.linkedInstances)
    requirement
    moduleName
    cp

-- The natives a program calls by reference, selected by name from its own
-- top-level bindings (`partitionNativeBindings`).
byName : String ->
  List String ->
  DeclFacts ->
  List CBind ->
  Result EmitFault (List CBind, List NativeSelection)
byName moduleName names facts binds =
  partitionNativeBindings moduleName facts binds names

-- [natives] splits the program's bindings into those the object emits and the
-- native references it reserves.
emitObjectWith : Bool ->
  NativeSiteEncoding ->
  (DeclFacts -> List CBind -> Result EmitFault (List CBind, List NativeSelection)) ->
  List String ->
  ManifestRequirement ->
  String ->
  CProgram ->
  EmitPlan ->
  Result EmitFault BytecodeObject
emitObjectWith whole sites selectNatives importedKeys requirement moduleName (cp@(CProgram binds _ _ impls _ facts)) plan =
  let checked =
    validateForEmission
      VmBackend
      plan.externRequirements.runtimeDomain
      requirement
      plan
      cp
  match checked.defects
    defect :: _ => Err (EmitFault moduleName (coreDefectMessage defect))
    [] =>
      if not (isEmpty checked.externFindings) then
        Err (EmitFault moduleName (renderExternRefusal checked.externFindings))
      else
        let state = newState ()
        state.binderTypes :=
          fold (table row => addBinderRow row table) empty facts.factBinders
        do
          (localBinds, natives) <- selectNatives facts binds
          reserveTop whole state moduleName facts localBinds
          implFrames <- reserveImplFrames
            state
            (omFromNames importedKeys omEmpty)
            impls
            plan
          let _ =
            map
              (unit => reference state (BytecodeFunction unit.index))
              (orderedUnits state)
          let _ = each (reserveNativeReference state) natives
          let _ = reserveGlobalValues state facts
          identity <- match plan.identity
            Ok identity => Ok identity
            Err _ =>
              Err (EmitFault moduleName "invalid planned type identities")
          let encode = match sites
            PackedStarts => packSite identity
            ObjectRanges =>
              loc =>
                let index = sourceSite state loc
                if index == 0 then
                  0
                else
                  shiftLeft 2 (siteFileShift + siteFileBits) + index
          let _ =
            state.nativeSites :=
              fold
                (table native =>
                  M.insert (native : NativeSelection).name encode table)
                empty
                natives
          let constructors =
            if whole then reserveProgramConstructors else reserveConstructors
          constructors
            state
            moduleName
            facts
            plan.constructorFacts
            identity.types
          reserveRuntimeExterns state plan.externRequirements
          reserveDictionaryTables
            state
            (omFromNames importedKeys omEmpty)
            facts
            plan
            implFrames
          let units = orderedUnits state
          let candidates =
            listLoopCandidates
              plan.trmc
              units
              (filterMap (frame => frame) (toList implFrames))
          emitUnits state candidates units
          initializer <- (if whole then
              emitProgramInitializer
            else
              emitInitializer)
            state
            moduleName
            plan.globalInit
          let object =
            BytecodeObject
              isaVersion
              abiVersion
              moduleName
              None
              []
              []
              (orderedConstants state)
              (reverse !state.references)
              (M.values !state.functions)
              (reverse !state.sites)
              initializer
          match validateObject object
            Err fault => Err (EmitFault moduleName (display fault))
            Ok () => Ok object
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "partitionNativeBindings" false) (mem "reserveNativeReference" false) (mem "NativeSelection" true))))
(DUse false (UseGroup ("backend" "bc_emit_dicts") ((mem "Apply" true) (mem "Operands" true) (mem "emitConstrained" false) (mem "emitMethod" false) (mem "noOperands" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "reserveImplFrames" false) (mem "reserveDictionaryTables" false))))
(DUse false (UseGroup ("backend" "bc_emit_extern") ((mem "reserveRuntimeExterns" false))))
(DUse false (UseGroup ("backend" "bc_emit_globals") ((mem "reserveGlobalValues" false) (mem "emitInitializer" false) (mem "emitProgramInitializer" false))))
(DUse false (UseGroup ("backend" "bc_emit_bindings") ((mem "emitRecursiveValue" false) (mem "emitGroupValues" false))))
(DUse false (UseGroup ("backend" "bc_emit_match") ((mem "emitDecision" false) (mem "emitOrdered" false))))
(DUse false (UseGroup ("backend" "bc_emit_pattern") ((mem "emitPattern" false) (mem "emitParameter" false) (mem "patternCanFail" false))))
(DUse false (UseGroup ("backend" "bc_emit_data") ((mem "reserveConstructors" false) (mem "reserveProgramConstructors" false) (mem "constructorFunction" false) (mem "constructorInfo" false) (mem "consFunction" false))))
(DUse false (UseGroup ("backend" "bc_emit_prim") ((mem "ScalarOp" true) (mem "binaryFramed" false) (mem "unaryFramed" false) (mem "appendFramed" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "addBinderRow" false))))
(DUse false (UseGroup ("backend" "bc_emit_range") ((mem "emitListRange" false) (mem "emitArrayRange" false))))
(DUse false (UseGroup ("backend" "bc_emit_trmc") ((mem "listLoopCandidates" false) (mem "supportsListFrame" false) (mem "emitListTail" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "FramedClause" false) (mem "FunctionFrame" false) (mem "FrameRead" false) (mem "FrameAccess" true) (mem "SlotBinding" false) (mem "Capture" false) (mem "ChildRole" true) (mem "BindingSite" true) (mem "layoutFunction" false))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true) (mem "assemble" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" true) (mem "FunctionCode" true) (mem "Reference" true))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "isaVersion" false))))
(DUse false (UseGroup ("backend" "bc_validate") ((mem "validateObject" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false) (mem "siteFileShift" false) (mem "siteFileBits" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "packSite" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "validateForEmission" false) (mem "coreDefectMessage" false) (mem "renderExternRefusal" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Lit" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeCtorId" true) (mem "namedRuntimeCtor" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CStmt" true) (mem "CField" true) (mem "CallSite" true) (mem "CallMode" true) (mem "originModule" false) (mem "DeclFacts" false) (mem "siteSentinelName" false) (mem "LinkedInstance" true) (mem "isRuntimeBoundHead" false) (mem "runtimeBoundKind" false))))
(DUse false (UseAlias ("set") "Labels"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omFromNames" false) (mem "omEmpty" false))))
(DTypeSig false "child" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "ChildRole") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "FramedNode"))))))
(DFunDef false "child" ((PVar "output") (PVar "node") (PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing framed child")))) (clause ((PCons (PTuple (PVar "role") (PVar "value")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "role") (EVar "wanted")) (EApp (EVar "Ok") (EVar "value")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EFieldAccess (EVar "node") "children"))))
(DTypeSig false "emitChild" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "ChildRole") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitChild" ((PVar "state") (PVar "output") (PVar "node") (PVar "role")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "role"))) (ELam ((PVar "value")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "value")))))
(DTypeSig false "rawAccess" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FrameAccess") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "rawAccess" ((PVar "output") (PCon "LocalSlot" (PVar "slot"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))))
(DFunDef false "rawAccess" ((PVar "output") (PCon "CaptureSlot" (PVar "slot"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 96))) (EListLit (EVar "slot")))))
(DFunDef false "rawAccess" ((PVar "output") (PCon "GlobalName" PWild)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "a capture cannot name an unresolved global"))))
(DTypeSig false "emitRead" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitRead" ((PVar "state") (PVar "output") (PVar "read")) (EMatch (EFieldAccess (EVar "read") "access") (arm (PCon "GlobalName" (PVar "name")) () (EApp (EApp (EApp (EVar "emitGlobalRead") (EVar "state")) (EVar "output")) (EVar "name"))) (arm (PVar "access") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rawAccess") (EVar "output")) (EVar "access"))) (ELam (PWild) (EApp (EVar "Ok") (EIf (EFieldAccess (EVar "read") "cell") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 9))) (EListLit)) (ELit LUnit))))))))
(DTypeSig false "emitGlobalRead" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitGlobalRead" ((PVar "state") (PVar "output") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants"))) (arm (PCon "Some" (PTuple (PVar "opcode") (PVar "operands"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "emitOrdinaryGlobal") (EVar "state")) (EVar "output")) (EVar "name")))))
(DTypeSig false "emitOrdinaryGlobal" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitOrdinaryGlobal" ((PVar "state") (PVar "output") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))) (arm (PCon "Some" (PVar "index")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 5))) (EListLit (EVar "index"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (arm (PCon "Some" (PTuple (PVar "index") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EVar "index") (ELit (LInt 0)))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "constructorInfo") (EVar "state")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "constant") (PLit (LInt 0)))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 11))) (EListLit (EVar "constant") (ELit (LInt 0)))))) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "constructorFunction") (EVar "state")) (EVar "name")) (EVar "constant")) (EVar "arity"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EVar "index") (ELit (LInt 0)))))))) (arm (PCon "None") () (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PCon "RuntimeTrue")) () (EApp (EApp (EApp (EVar "emitBool") (EVar "state")) (EVar "output")) (EVar "True"))) (arm (PCon "Some" (PCon "RuntimeFalse")) () (EApp (EApp (EApp (EVar "emitBool") (EVar "state")) (EVar "output")) (EVar "False"))) (arm (PCon "Some" (PCon "RuntimeNil")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 14))) (EListLit)))) (arm (PCon "Some" (PCon "RuntimeCons")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "consFunction") (EVar "state"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EVar "index") (ELit (LInt 0)))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "unresolved global: ")) (EVar "name"))))))))))))
(DTypeSig false "emitBool" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitBool" ((PVar "state") (PVar "output") (PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LBool") (EVar "value")))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "index")))))))
(DTypeSig false "emitMany" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitMany" ((PVar "state")) (EApp (EVar "emitManyWith") (EApp (EVar "emitExpr") (EVar "state"))))
(DTypeSig false "emitManyWith" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitManyWith" ((PVar "emit") (PVar "output")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "base") (PCons (PTuple PWild (PVar "value")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emit") (ERecordUpdate (EVar "output") ((fa "stackBase" (EVar "base"))))) (EVar "value"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "base") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EVar "go") (EFieldAccess (EVar "output") "stackBase"))))
(DTypeSig false "emitCaptures" (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "Capture")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "emitCaptures" ((PVar "output")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "capture") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rawAccess") (EVar "output")) (EFieldAccess (EAnnot (EVar "capture") (TyCon "Capture")) "source"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig false "storePattern" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "storePattern" ((PVar "state") (PVar "output") (PVar "pattern") (PVar "bindings")) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitPattern") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam (PWild) (EIf (EApp (EVar "patternCanFail") (EVar "pattern")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "freshLabel") (EVar "output"))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "done")))))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "failed")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 28))) (EListLit (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done")))))) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "patternBindings" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "SlotBinding"))))))
(DFunDef false "patternBindings" ((PVar "output") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "bindings") (arm (PList (PTuple (PCon "PatternSite") (PVar "bindings"))) () (EApp (EVar "Ok") (EVar "bindings"))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing let-pattern frame bindings"))))))
(DTypeSig false "emitLet" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "Pat") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitLet" ((PVar "state") (PVar "output") (PVar "node") (PVar "pattern")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LetRhs"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "patternBindings") (EVar "output")) (EVar "node"))) (ELam ((PVar "bindings")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "storePattern") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LetBody")))))))))
(DTypeSig false "emitIf" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitIf" ((PVar "state") (PVar "output") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Condition"))) (ELam (PWild) (ELet false (PVar "no") (EApp (EVar "freshLabel") (EVar "output")) (ELet false (PVar "done") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "no"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "ThenBranch"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "done"))))) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "no"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "ElseBranch"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done"))))))))))))))))
(DTypeSig false "emitClosure" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FunctionFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitClosure" ((PVar "state") (PVar "output") (PVar "frame")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "frameIndex") (EVar "state")) (EFieldAccess (EFieldAccess (EVar "output") "unit") "owner")) (EFieldAccess (EVar "frame") "identity"))) (ELam ((PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitCaptures") (EVar "output")) (EFieldAccess (EVar "frame") "captures"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EVar "index") (EApp (EVar "length") (EFieldAccess (EVar "frame") "captures"))))))))))
(DTypeSig false "emitLambda" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitLambda" ((PVar "state") (PVar "output") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "functions") (arm (PList (PTuple (PLit (LInt 0)) (PVar "frame"))) () (EApp (EApp (EApp (EVar "emitClosure") (EVar "state")) (EVar "output")) (EVar "frame"))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing lambda frame"))))))
(DTypeSig false "boundOpcode" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Int"))))
(DFunDef false "boundOpcode" ((PVar "name") (PVar "tail")) (EMatch (ETuple (EApp (EVar "runtimeBoundKind") (EVar "name")) (EVar "tail")) (arm (PTuple (PCon "Some" (PLit (LInt 3))) (PCon "False")) () (ELit (LInt 117))) (arm (PTuple (PCon "Some" (PLit (LInt 3))) (PCon "True")) () (ELit (LInt 118))) (arm (PTuple (PCon "Some" (PLit (LInt 2))) (PCon "False")) () (ELit (LInt 115))) (arm (PTuple (PCon "Some" (PLit (LInt 2))) (PCon "True")) () (ELit (LInt 116))) (arm (PTuple (PCon "Some" (PLit (LInt 1))) (PCon "False")) () (ELit (LInt 102))) (arm (PTuple (PCon "Some" (PLit (LInt 1))) (PCon "True")) () (ELit (LInt 104))) (arm (PTuple PWild (PCon "False")) () (ELit (LInt 101))) (arm (PTuple PWild (PCon "True")) () (ELit (LInt 103)))))
(DTypeSig false "emitCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "CallSite") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitCall" ((PVar "state") (PVar "output") (PVar "node") (PCon "CallSite" (PVar "mode") (PVar "requestedTail") (PVar "loc"))) (ELet false (PVar "tail") (EBinOp "&&" (EVar "requestedTail") (EFieldAccess (EVar "output") "allowTailCalls")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "AppHead"))) (ELam ((PVar "head")) (ELet false (PVar "args") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "role") PWild)) (EBinOp "/=" (EVar "role") (EVar "AppHead")))) (EFieldAccess (EVar "node") "children")) (EMatch (EFieldAccess (EVar "head") "source") (arm (PCon "CVar" (PVar "name") PWild) ((GBool (EApp (EVar "isRuntimeBoundHead") (EVar "name")))) (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "args")) (ELit (LInt 2))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "file bound requires a grant and thunk"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EApp (EApp (EVar "boundOpcode") (EVar "name")) (EVar "tail"))) (EListLit))))))) (arm (PCon "CMethod" (PVar "name") (PVar "evidence")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "head")) (EVar "name")) (EVar "evidence")) (EApp (EApp (EApp (EVar "callOperands") (EApp (EVar "emitExpr") (EVar "state"))) (EVar "output")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "callApply") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail")))) (arm (PCon "CDict" PWild (PVar "routes")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConstrained") (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "head")) (EVar "routes")) (EApp (EApp (EApp (EVar "callOperands") (EApp (EApp (EVar "emitArgumentOf") (EVar "state")) (EApp (EVar "globalCallee") (EVar "head")))) (EVar "output")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "callApply") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOrdinaryCall") (EVar "state")) (EVar "output")) (EVar "head")) (EVar "args")) (EVar "mode")) (EVar "tail")) (EVar "loc")))))))))
(DTypeSig false "callApply" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyCon "Apply"))))))
(DFunDef false "callApply" ((PVar "state") (PVar "output") (PVar "loc") (PVar "tail")) (EApp (EApp (EVar "Apply") (EApp (EApp (EApp (EApp (EVar "emitDynamicCall") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "emitExactCall") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail")))))
(DTypeSig false "emitExactCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "emitExactCall" ((PVar "state") (PVar "output") (PVar "loc") (PVar "tail") (PVar "index") (PVar "count")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc"))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 33)) (ELit (LInt 29)))) (EListLit (EVar "index") (EVar "count"))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 112)) (ELit (LInt 111)))) (EListLit (EVar "index") (EVar "count") (EVar "site")))))))
(DTypeSig false "emitDynamicCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitDynamicCall" ((PVar "state") (PVar "output") (PVar "loc") (PVar "tail") (PVar "count")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc"))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 34)) (ELit (LInt 32)))) (EListLit (EVar "count"))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 110)) (ELit (LInt 109)))) (EListLit (EVar "count") (EVar "site")))))))
(DTypeSig false "callOperands" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyCon "Operands")))))
(DFunDef false "callOperands" ((PVar "emit") (PVar "output") (PVar "args")) (ERecordCreate "Operands" ((fa "count" (EApp (EVar "length") (EVar "args"))) (fa "push" (ELam ((PVar "beneath")) (EApp (EApp (EApp (EVar "emitManyWith") (EVar "emit")) (ERecordUpdate (EVar "output") ((fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (EVar "beneath")))))) (EVar "args")))))))
(DTypeSig false "globalCallee" (TyFun (TyCon "FramedNode") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "globalCallee" ((PVar "head")) (EMatch (EFieldAccess (EVar "head") "reads") (arm (PCons (PVar "callee") PWild) () (EMatch (EFieldAccess (EVar "callee") "access") (arm (PCon "GlobalName" (PVar "name")) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None")))) (arm (PList) () (EVar "None"))))
(DTypeSig false "emitArgumentOf" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitArgumentOf" ((PVar "state") (PVar "callee")) (EMatch (EApp (EApp (EVar "andThen") (EVar "callee")) (ELam ((PVar "name")) (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "nativeSites"))))) (arm (PCon "Some" (PVar "pack")) () (EApp (EApp (EVar "emitPackedArgument") (EVar "state")) (EVar "pack"))) (arm (PCon "None") () (EApp (EVar "emitExpr") (EVar "state")))))
(DTypeSig false "emitOrdinaryCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyFun (TyCon "CallMode") (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitOrdinaryCall" ((PVar "state") (PVar "output") (PVar "head") (PVar "args") (PVar "mode") (PVar "tail") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "builtInPlace") (EVar "state")) (EVar "head")) (EApp (EVar "length") (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "opcode") (PVar "operands"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFunctionCall") (EVar "state")) (EVar "output")) (EVar "head")) (EVar "args")) (EVar "mode")) (EVar "tail")) (EVar "loc")))))
(DTypeSig false "builtInPlace" (TyFun (TyCon "EmitState") (TyFun (TyCon "FramedNode") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "builtInPlace" ((PVar "state") (PVar "head") (PVar "count")) (EMatch (ETuple (EFieldAccess (EVar "head") "source") (EFieldAccess (EVar "head") "reads")) (arm (PTuple (PCon "CVar" PWild PWild) (PList (PVar "read"))) () (EMatch (EFieldAccess (EVar "read") "access") (arm (PCon "GlobalName" (PVar "name")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "count") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants"))))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))))) (EMatch (EApp (EApp (EVar "constructorInfo") (EVar "state")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) () (EIf (EBinOp "==" (EVar "arity") (EVar "count")) (EApp (EVar "Some") (ETuple (ELit (LInt 11)) (EListLit (EVar "constant") (EVar "arity")))) (EVar "None"))) (arm (PCon "None") () (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PCon "RuntimeCons")) ((GBool (EBinOp "==" (EVar "count") (ELit (LInt 2))))) (EApp (EVar "Some") (ETuple (ELit (LInt 13)) (EListLit)))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "emitFunctionCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyFun (TyCon "CallMode") (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitFunctionCall" ((PVar "state") (PVar "output") (PVar "head") (PVar "args") (PVar "mode") (PVar "tail") (PVar "loc")) (EBlock (DoLet false false (PVar "count") (EApp (EVar "length") (EVar "args"))) (DoLet false false (PVar "direct") (EMatch (ETuple (EFieldAccess (EVar "head") "source") (EFieldAccess (EVar "head") "reads")) (arm (PTuple (PCon "CVar" PWild PWild) (PList (PVar "read"))) () (EMatch (EFieldAccess (EVar "read") "access") (arm (PCon "GlobalName" (PVar "name")) () (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (arm (PCon "Some" (PAs "target" (PTuple PWild (PVar "arity")))) ((GBool (EBinOp ">" (EVar "arity") (ELit (LInt 0))))) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "target")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "emitArgs") (EApp (EVar "emitManyWith") (EApp (EApp (EVar "emitArgumentOf") (EVar "state")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "direct"))))) (DoLet false false (PVar "resolvedMode") (EMatch (ETuple (EVar "direct") (EVar "mode")) (arm (PTuple (PCon "Some" (PTuple PWild (PTuple PWild (PVar "arity")))) (PCon "CallDynamic")) ((GBool (EBinOp "==" (EVar "count") (EVar "arity")))) (EVar "CallExact")) (arm PWild () (EVar "mode")))) (DoLet false false (PVar "directCall") (ELam ((PVar "opcode") (PVar "located") (PVar "index")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc"))) (DoLet false false (PVar "operands") (EListLit (EVar "index") (EVar "count"))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "located")) (EBinOp "++" (EVar "operands") (EListLit (EVar "site"))))))))) (DoLet false false (PVar "indexRead") (EMatch (ETuple (EVar "direct") (EVar "args")) (arm (PTuple (PCon "Some" (PTuple (PVar "name") (PTuple PWild (PLit (LInt 3))))) (PList (PTuple PWild (PVar "site")) (PVar "array") (PVar "index"))) ((GBool (EBinOp "==" (EVar "name") (EVar "coreArrayIndexAt")))) (EApp (EApp (EVar "map") (ELam ((PVar "at")) (ETuple (EVar "at") (EListLit (EVar "array") (EVar "index"))))) (EApp (EApp (EVar "indexReadSite") (EVar "state")) (EVar "site")))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (ETuple (EVar "indexRead") (EVar "direct") (EVar "resolvedMode")) (arm (PTuple (PCon "Some" (PTuple (PVar "site") (PVar "operands"))) PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EVar "operands"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 114))) (EListLit (EVar "site"))))))) (arm (PTuple PWild (PCon "Some" (PTuple PWild (PTuple (PVar "index") (PVar "arity")))) (PCon "CallExact")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitArgs") (EVar "output")) (EVar "args"))) (ELam (PWild) (EMatch (EApp (EApp (EVar "M.get") (EVar "index")) (EUnOp "!" (EFieldAccess (EVar "state") "inlineOpcodes"))) (arm (PCon "Some" (PTuple (PVar "opcode") (PVar "operands"))) ((GBool (EBinOp "==" (EVar "arity") (EVar "count")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")))) (arm PWild () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "directCall") (EIf (EVar "tail") (ELit (LInt 33)) (ELit (LInt 29)))) (EIf (EVar "tail") (ELit (LInt 112)) (ELit (LInt 111)))) (EVar "index")))))))) (arm (PTuple PWild (PCon "Some" (PTuple PWild (PTuple (PVar "index") PWild))) (PCon "CallPartial" PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitArgs") (EVar "output")) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 30))) (EListLit (EVar "index") (EVar "count"))))))) (arm (PTuple PWild (PCon "Some" (PTuple PWild (PTuple (PVar "index") PWild))) (PCon "CallOver" PWild)) ((GBool (EApp (EVar "not") (EVar "tail")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitArgs") (EVar "output")) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "directCall") (ELit (LInt 31))) (ELit (LInt 113))) (EVar "index")))))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "head"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitArgs") (ERecordUpdate (EVar "output") ((fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (ELit (LInt 1))))))) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "emitDynamicCall") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail")) (EVar "count"))))))))))))
(DTypeSig false "coreArrayIndexAt" (TyCon "String"))
(DFunDef false "coreArrayIndexAt" () (EApp (EApp (EVar "encodePair") (EVar "preludeModuleId")) (ELit (LString "arrayIndexAt"))))
(DTypeSig false "indexReadSite" (TyFun (TyCon "EmitState") (TyFun (TyCon "FramedNode") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "indexReadSite" ((PVar "state") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "source") (arm (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LString" (PVar "file"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "column"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endColumn")))) PWild) ((GBool (EBinOp "==" (EVar "name") (EVar "siteSentinelName")))) (EApp (EVar "Some") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "emitPackedArgument" (TyFun (TyCon "EmitState") (TyFun (TyFun (TyCon "Loc") (TyCon "Int")) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitPackedArgument" ((PVar "state") (PVar "pack") (PVar "output") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "source") (arm (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LString" (PVar "file"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "column"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endColumn")))) (PVar "site")) ((GBool (EBinOp "==" (EVar "name") (EVar "siteSentinelName")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitSiteSentinel") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site")) (ELam (PWild) (EApp (EVar "pack") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn")))))) (arm PWild () (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "node")))))
(DTypeSig false "consValues" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "consValues" ((PVar "output") (PVar "count")) (EIf (EBinOp ">" (EVar "count") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 13))) (EListLit))) (DoExpr (EApp (EApp (EVar "consValues") (EVar "output")) (EBinOp "-" (EVar "count") (ELit (LInt 1)))))) (ELit LUnit)))
(DTypeSig false "emitBlock" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitBlock" ((PVar "state") (PVar "output") (PVar "node")) (ELetGroup ((lgb "start" (clause ((PVar "statements")) (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "statements")) (EFieldAccess (EVar "node") "children")) (EFieldAccess (EVar "node") "bindings")))) (lgb "unit" (clause ((PLit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EVar "LUnit"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "index")))))))) (lgb "go" (clause (PWild (PList) (PList) (PList)) (EApp (EVar "unit") (ELit LUnit))) (clause ((PVar "i") (PCons (PVar "statement") (PVar "rest")) (PCons (PTuple (PCon "StatementValue" (PVar "j")) (PVar "value")) (PVar "children")) (PCons (PTuple (PCon "StatementSite" (PVar "k")) (PVar "bindings")) (PVar "moreBindings"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "i") (EVar "j")) (EBinOp "/=" (EVar "i") (EVar "k"))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "misordered block frame"))) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "statement") (arm (PCon "CSLet" (PCon "True") (PVar "pattern") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "emitRecursiveValue") (EApp (EApp (EVar "emitExpr") (EVar "state")) (ERecordUpdate (EVar "output") ((fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (ELit (LInt 1)))))))) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "value"))) (arm PWild () (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "value"))))) (ELam (PWild) (EMatch (EVar "statement") (arm (PCon "CSExpr" PWild) () (EIf (EApp (EVar "isEmpty") (EVar "rest")) (EApp (EVar "Ok") (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "children")) (EVar "moreBindings")))))) (arm (PCon "CSLet" (PVar "recursive") (PVar "pattern") PWild) () (EApp (EApp (EVar "$core.andThen") (EIf (EVar "recursive") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EApp (EApp (EVar "storePattern") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "children")) (EVar "moreBindings"))))) (arm (PCon "CSAssign" PWild PWild) () (EMatch (EVar "bindings") (arm (PList (PVar "binding")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EFieldAccess (EVar "binding") "slot")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "children")) (EVar "moreBindings"))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing assignment frame binding"))))))))))) (clause (PWild PWild PWild PWild) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "incomplete block frame")))))) (EVar "start")))
(DTypeSig false "emitRecord" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitRecord" ((PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "fields")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors"))) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) ((GBool (EBinOp "==" (EVar "arity") (EApp (EVar "length") (EVar "fields"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "node") "children"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 11))) (EListLit (EVar "constant") (EVar "arity"))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "record has no matching constructor metadata"))))))
(DTypeSig false "saveUpdates" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))))))
(DFunDef false "saveUpdates" ((PVar "state") (PVar "output")) (ELetGroup ((lgb "go" (clause ((PList) (PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PCon "CField" PWild (PVar "ordinal") PWild) (PVar "fields")) (PCons (PTuple (PCon "FieldValue" PWild) (PVar "value")) (PVar "children"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "value"))) (ELam (PWild) (ELet false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "fields")) (EVar "children"))) (ELam ((PVar "rest")) (EApp (EVar "Ok") (EBinOp "::" (ETuple (EVar "ordinal") (EVar "slot")) (EVar "rest")))))))))) (clause (PWild PWild) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "record update frame disagrees with fields")))))) (EVar "go")))
(DTypeSig false "rebuildFields" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "rebuildFields" ((PVar "output") (PVar "base") (PVar "arity") (PVar "updates")) (ELetGroup ((lgb "go" (clause ((PVar "ordinal")) (EIf (EBinOp "<" (EVar "ordinal") (EVar "arity")) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "ordinal")) (EVar "updates")) (arm (PCon "Some" (PVar "slot")) () (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "base")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 16))) (EListLit (EVar "ordinal")))))))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "ordinal") (ELit (LInt 1)))))) (ELit LUnit))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "emitUpdate" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "emitUpdate" ((PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "fields") (PVar "variant")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors"))) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) ((GBool (EApp (EApp (EVar "all") (ELam ((PCon "CField" PWild (PVar "ordinal") PWild)) (EBinOp "&&" (EBinOp ">=" (EVar "ordinal") (ELit (LInt 0))) (EBinOp "<" (EVar "ordinal") (EVar "arity"))))) (EVar "fields")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Receiver"))) (ELam (PWild) (ELet false (PVar "base") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "base"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "saveUpdates") (EVar "state")) (EVar "output")) (EVar "fields")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "role") PWild)) (EBinOp "/=" (EVar "role") (EVar "Receiver")))) (EFieldAccess (EVar "node") "children")))) (ELam ((PVar "updates")) (ELet false PWild (EIf (EVar "variant") (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "base")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 18))) (EListLit (EVar "constant") (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit)))) (ELit LUnit)) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "rebuildFields") (EVar "output")) (EVar "base")) (EVar "arity")) (EApp (EVar "M.fromList") (EVar "updates"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 11))) (EListLit (EVar "constant") (EVar "arity"))))))))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "update has no matching constructor metadata"))))))
(DTypeSig false "guardScope" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "CExpr") (TyCon "FunctionEmit"))))
(DFunDef false "guardScope" ((PVar "output") (POr (PCon "CVar" PWild PWild) (PCon "CApp" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CBlock" PWild) (PCon "CDecision" PWild PWild PWild))) (EVar "output"))
(DFunDef false "guardScope" ((PVar "output") (POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EVar "None")))))
(DFunDef false "guardScope" ((PVar "output") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "guardScope") (EVar "output")) (EVar "e")))
(DTypeSig false "dropPending" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "dropPending" ((PVar "output") (PVar "count")) (EIf (EBinOp ">" (EVar "count") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit))) (DoExpr (EApp (EApp (EVar "dropPending") (EVar "output")) (EBinOp "-" (EVar "count") (ELit (LInt 1)))))) (ELit LUnit)))
(DTypeSig false "emitFallthrough" (TyFun (TyCon "FunctionEmit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))
(DFunDef false "emitFallthrough" ((PVar "output")) (EApp (EVar "Ok") (EMatch (EFieldAccess (EVar "output") "fallthroughTarget") (arm (PCon "Some" (PVar "target")) () (EBlock (DoExpr (EApp (EApp (EVar "dropPending") (EVar "output")) (EFieldAccess (EVar "output") "stackBase"))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "target")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 27))) (EListLit (ELit (LInt 0))))))))
(DTypeSig false "emitSentinelCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "CallSite") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitSentinelCall" ((PVar "state") (PVar "output") (PVar "node") (PVar "site")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "AppHead"))) (ELam ((PVar "head")) (EMatch (EFieldAccess (EVar "head") "reads") (arm (PList (PVar "read")) ((GBool (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "read") "access") (EApp (EVar "GlobalName") (EVar "fallthroughName"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "fallthroughName")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))))))) (EApp (EVar "emitFallthrough") (EVar "output"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitCall") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site")))))))
(DTypeSig false "emitSiteSentinel" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "CallSite") (TyFun (TyFun (TyCon "Unit") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitSiteSentinel" ((PVar "state") (PVar "output") (PVar "node") (PVar "site") (PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "AppHead"))) (ELam ((PVar "head")) (EMatch (EFieldAccess (EVar "head") "reads") (arm (PList (PVar "read")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "read") "access") (EApp (EVar "GlobalName") (EVar "siteSentinelName"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "siteSentinelName")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "siteSentinelName")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "siteSentinelName")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants"))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (EApp (EVar "value") (ELit LUnit))))) (ELam ((PVar "constant")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "constant"))))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitCall") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site")))))))
(DTypeSig false "emitExpr" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitExpr" ((PVar "state") (PVar "output") (PVar "node")) (EApp (EApp (EApp (EVar "emitFramed") (EVar "state")) (EApp (EApp (EVar "guardScope") (EVar "output")) (EFieldAccess (EVar "node") "source"))) (EVar "node")))
(DTypeSig false "emitFramed" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitFramed" ((PVar "state") (PVar "output") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "source") (arm (PCon "CLit" (PVar "value")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EVar "value"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "index"))))))) (arm (PCon "CVar" PWild PWild) () (EMatch (EFieldAccess (EVar "node") "reads") (arm (PList (PVar "read")) () (EApp (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output")) (EVar "read"))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "variable has no unique framed read")))))) (arm (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LUnit"))) (PVar "site")) ((GBool (EBinOp "==" (EVar "name") (EVar "fallthroughName")))) (EApp (EApp (EApp (EApp (EVar "emitSentinelCall") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site"))) (arm (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LString" (PVar "file"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "column"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endColumn")))) (PVar "site")) ((GBool (EBinOp "==" (EVar "name") (EVar "siteSentinelName")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitSiteSentinel") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site")) (ELam (PWild) (EApp (EApp (EVar "sourceSite") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn")))))) (arm (PCon "CApp" PWild PWild (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "emitCall") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site"))) (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EApp (EVar "emitLambda") (EVar "state")) (EVar "output")) (EVar "node"))) (arm (PCon "CLet" (PCon "False") (PVar "pattern") PWild PWild) () (EApp (EApp (EApp (EApp (EVar "emitLet") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "pattern"))) (arm (PCon "CLet" (PCon "True") (PVar "pattern") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "LetRhs"))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "patternBindings") (EVar "output")) (EVar "node"))) (ELam ((PVar "bindings")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitRecursiveValue") (EApp (EApp (EVar "emitExpr") (EVar "state")) (ERecordUpdate (EVar "output") ((fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (ELit (LInt 1)))))))) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "value"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LetBody"))))))))) (arm (PCon "CLetGroup" (PVar "binds") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupValues") (EApp (EApp (EVar "emitExpr") (EVar "state")) (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EVar "None")) (fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (ELit (LInt 1)))))))) (EApp (EApp (EVar "emitClosure") (EVar "state")) (EVar "output"))) (EVar "output")) (EVar "node")) (EVar "binds"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LetBody"))))) (arm (PCon "CIf" PWild PWild PWild) () (EApp (EApp (EApp (EVar "emitIf") (EVar "state")) (EVar "output")) (EVar "node"))) (arm (PCon "CTuple" (PVar "values")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "node") "children"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 12))) (EListLit (EApp (EVar "length") (EVar "values")))))))) (arm (PCon "CList" (PVar "values")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "node") "children"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 14))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EVar "consValues") (EVar "output")) (EApp (EVar "length") (EVar "values")))))))) (arm (PCon "CArray" (PVar "values")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "node") "children"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 15))) (EListLit (EApp (EVar "length") (EVar "values")))))))) (arm (PCon "CMatch" PWild (PVar "arms")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Scrutinee"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitOrdered") (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms"))))) (arm (PCon "CDecision" PWild (PVar "arms") (PVar "tree")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Scrutinee"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecision") (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms")) (EVar "tree"))))) (arm (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 13))) (EListLit)))))))) (arm (PCon "CBinPrim" (PLit (LString "++")) PWild PWild (PVar "tag") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam ((PVar "leftNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam ((PVar "rightNode")) (EMatch (EFieldAccess (EVar "leftNode") "source") (arm (PCon "CList" (PCons PWild PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "leftNode") "children"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "rightNode"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "consValues") (EVar "output")) (EApp (EVar "length") (EFieldAccess (EVar "leftNode") "children"))))))))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "appendFramed") (EVar "state")) (EVar "tag")) (EVar "leftNode")) (EVar "rightNode"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "opcode") (PVar "operands")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")))))))))))))))))) (arm (PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") (PVar "site")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam ((PVar "leftNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam ((PVar "rightNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "binaryFramed") (EVar "state")) (EVar "op")) (EVar "tag")) (EVar "leftNode")) (EVar "rightNode"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "opcode") (PVar "kind") (PVar "checked")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam (PWild) (ELet false (PVar "operands") (EIf (EVar "checked") (EListLit (EVar "kind") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "site"))) (EListLit (EVar "kind"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands"))))))))))))))))) (arm (PCon "CUnOp" (PVar "op") PWild (PVar "tag") (PVar "loc")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "UnaryOperand"))) (ELam ((PVar "valueNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "unaryFramed") (EVar "state")) (EVar "op")) (EVar "tag")) (EVar "valueNode"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "opcode") (PVar "operands")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "UnaryOperand"))) (ELam (PWild) (ELet false (PVar "located") (EMatch (EVar "operands") (arm (PList (PVar "kind") PWild) () (EListLit (EVar "kind") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc")))) (arm PWild () (EVar "operands"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "located"))))))))))))) (arm (PCon "CRecord" (PVar "name") (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitRecord") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "fields"))) (arm (PCon "CFieldAccess" PWild (PLit (LString "value")) (PLit (LString "")) (PVar "ordinal")) ((GBool (EBinOp "==" (EVar "ordinal") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Receiver"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 9))) (EListLit)))))) (arm (PCon "CFieldAccess" PWild PWild (PVar "name") (PVar "ordinal")) () (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors"))) (arm (PCon "Some" (PTuple PWild (PVar "arity"))) ((GBool (EBinOp "&&" (EBinOp ">=" (EVar "ordinal") (ELit (LInt 0))) (EBinOp "<" (EVar "ordinal") (EVar "arity"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Receiver"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 16))) (EListLit (EVar "ordinal"))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "field has no matching record metadata")))))) (arm (PCon "CRecordUpdate" (PVar "name") PWild (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUpdate") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "fields")) (EVar "False"))) (arm (PCon "CVariantUpdate" (PVar "name") PWild (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUpdate") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "fields")) (EVar "True"))) (arm (PCon "CRangeList" PWild PWild (PVar "inclusive")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RangeStart"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RangeEnd"))) (ELam (PWild) (EApp (EApp (EApp (EVar "emitListRange") (EVar "state")) (EVar "output")) (EVar "inclusive"))))))) (arm (PCon "CRangeArray" PWild PWild (PVar "inclusive")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RangeStart"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RangeEnd"))) (ELam (PWild) (EApp (EApp (EApp (EVar "emitArrayRange") (EVar "state")) (EVar "output")) (EVar "inclusive"))))))) (arm (PCon "CBlock" (PVar "statements")) () (EApp (EApp (EApp (EApp (EVar "emitBlock") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "statements"))) (arm (PCon "CMethod" (PVar "name") (PVar "evidence")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "noOperands")) (EApp (EVar "valueApply") (EVar "output")))) (arm (PCon "CDict" PWild (PVar "routes")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConstrained") (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "routes")) (EVar "noOperands")) (EApp (EVar "valueApply") (EVar "output")))) (arm (PCon "CStatic" PWild) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "static marker survived framing"))))))
(DTypeSig false "valueApply" (TyFun (TyCon "FunctionEmit") (TyCon "Apply")))
(DFunDef false "valueApply" ((PVar "output")) (EApp (EApp (EVar "Apply") (ELam ((PVar "count")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 32))) (EListLit (EVar "count"))))) (EVar "None")))
(DTypeSig false "parameters" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "SlotBinding"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "parameters" ((PVar "state") (PVar "output") (PVar "failed") (PVar "patterns") (PVar "bindings")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "slot") (PCons (PTuple (PVar "pattern") (PVar "names")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitParameter") (EVar "state")) (EVar "output")) (EVar "slot")) (EVar "pattern")) (EVar "names")) (EVar "failed"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "slot") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EApp (EVar "zip") (EVar "patterns")) (EVar "bindings")))))
(DTypeSig false "emitClause" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "FramedClause") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitClause" ((PVar "emitBody") (PVar "state") (PVar "output") (PVar "failed") (PVar "clause")) (EBlock (DoLet false false (PCon "CClause" (PVar "patterns") PWild) (EFieldAccess (EVar "clause") "source")) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "parameters") (EVar "state")) (EVar "output")) (EVar "failed")) (EVar "patterns")) (EFieldAccess (EVar "clause") "parameters"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitBody") (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EApp (EVar "Some") (EVar "failed")))))) (EFieldAccess (EVar "clause") "body"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 35))) (EListLit))))))))))
(DTypeSig false "targetsLabel" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyCon "Bool"))))
(DFunDef false "targetsLabel" ((PVar "target")) (EApp (EVar "any") (ELam ((PVar "item")) (EMatch (EVar "item") (arm (PCon "Emit" PWild (PVar "operands")) () (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "LabelTarget") (EVar "target"))))) (EVar "operands"))) (arm (PCon "Label" PWild) () (EVar "False"))))))
(DTypeSig false "emitClauses" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "FramedClause")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitClauses" ((PVar "emitBody") (PVar "state") (PVar "output")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 27))) (EListLit (EApp (EApp (EVar "sourceSite") (EVar "state")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "site")))))) (clause ((PList (PVar "clause"))) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitClause") (EVar "emitBody")) (EVar "state")) (EVar "output")) (EVar "failed")) (EVar "clause"))) (ELam (PWild) (ELet false (PCon "CClause" (PVar "patterns") PWild) (EFieldAccess (EVar "clause") "source") (ELet false PWild (EIf (EBinOp "||" (EApp (EApp (EVar "any") (EVar "patternCanFail")) (EVar "patterns")) (EApp (EApp (EVar "targetsLabel") (EVar "failed")) (EUnOp "!" (EFieldAccess (EVar "output") "code")))) (EBlock (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "failed")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 27))) (EListLit (EApp (EApp (EVar "sourceSite") (EVar "state")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "site")))))) (ELit LUnit)) (EApp (EVar "Ok") (ELit LUnit)))))))) (clause ((PCons (PVar "clause") (PVar "rest"))) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitClause") (EVar "emitBody")) (EVar "state")) (EVar "output")) (EVar "failed")) (EVar "clause"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "failed"))) (EApp (EVar "go") (EVar "rest"))))))))) (EVar "go")))
(DTypeSig false "emitListUnit" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "SelfRef") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitListUnit" ((PVar "state") (PVar "output") (PVar "self")) (ELet false (PVar "builder") (EApp (EVar "freshSlot") (EVar "output")) (ELet false (PVar "loop") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 105))) (EListLit)) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "builder"))) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "loop"))) (EApp (EApp (EApp (EApp (EVar "emitClauses") (ELam ((PVar "out") (PVar "node")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitListTail") (EApp (EVar "emitExpr") (EVar "state"))) (EVar "state")) (ERecordUpdate (EVar "out") ((fa "allowTailCalls" (EVar "False"))))) (EVar "self")) (EVar "builder")) (EVar "loop")) (EVar "node")))) (EVar "state")) (EVar "output")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "clauses"))))))))
(DTypeSig false "functionCodeOrder" (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyApp (TyCon "List") (TyCon "AsmItem"))))
(DFunDef false "functionCodeOrder" ((PVar "items")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild (PVar "code")) (EVar "code")) (clause ((PCons (PAs "item" (PCon "Label" (PVar "label"))) (PVar "rest")) (PVar "returning") (PVar "targets") (PVar "code")) (EBlock (DoLet false false (PVar "next") (EIf (EVar "returning") (EApp (EApp (EVar "Labels.insert") (EVar "label")) (EVar "targets")) (EVar "targets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "returning")) (EVar "next")) (EBinOp "::" (EVar "item") (EVar "code")))))) (clause ((PCons (PAs "item" (PCon "Emit" (PLit (LInt 19)) (PList (PCon "LabelTarget" (PVar "target"))))) (PVar "rest")) PWild (PVar "targets") (PVar "code")) (EIf (EApp (EApp (EVar "Labels.has") (EVar "target")) (EVar "targets")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "True")) (EVar "targets")) (EBinOp "::" (EApp (EApp (EVar "Emit") (ELit (LInt 35))) (EListLit)) (EVar "code"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "False")) (EVar "targets")) (EBinOp "::" (EVar "item") (EVar "code"))))) (clause ((PCons (PAs "item" (PCon "Emit" (PLit (LInt 35)) (PList))) (PVar "rest")) PWild (PVar "targets") (PVar "code")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "True")) (EVar "targets")) (EBinOp "::" (EVar "item") (EVar "code")))) (clause ((PCons (PVar "item") (PVar "rest")) PWild (PVar "targets") (PVar "code")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "False")) (EVar "targets")) (EBinOp "::" (EVar "item") (EVar "code")))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "items")) (EVar "False")) (EVar "empty")) (EListLit))))
(DTypeSig false "emitUnit" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "SelfRef")) (TyFun (TyCon "FunctionUnit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitUnit" ((PVar "state") (PVar "candidates") (PVar "unit")) (EBlock (DoLet false false (PVar "output") (EApp (EVar "newFunction") (EVar "unit"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "unit") "name")) (EVar "candidates")) (arm (PCon "Some" (PVar "self")) ((GBool (EApp (EApp (EVar "supportsListFrame") (EVar "self")) (EFieldAccess (EVar "unit") "frame")))) (EApp (EApp (EApp (EVar "emitListUnit") (EVar "state")) (EVar "output")) (EVar "self"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitClauses") (EApp (EVar "emitExpr") (EVar "state"))) (EVar "state")) (EVar "output")) (EFieldAccess (EFieldAccess (EVar "unit") "frame") "clauses"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EApp (EVar "functionCodeOrder") (EUnOp "!" (EFieldAccess (EVar "output") "code")))) (EListLit)) (arm (PCon "Err" (PVar "fault")) () (EApp (EApp (EVar "failure") (EVar "output")) (EApp (EVar "display") (EVar "fault")))) (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))))) (ELam ((PVar "assembled")) (ELet false (PVar "code") (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EFieldAccess (EVar "unit") "name")) (EFieldAccess (EFieldAccess (EVar "unit") "frame") "argumentCount")) (EUnOp "!" (EFieldAccess (EVar "output") "nextSlot"))) (EApp (EVar "length") (EFieldAccess (EFieldAccess (EVar "unit") "frame") "captures"))) (EFieldAccess (EVar "assembled") "code")) (EApp (EVar "Ok") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "unit") "index")) (EVar "code")) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))))))))))))
(DTypeSig false "reserveTop" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "reserveTop" ((PVar "whole") (PVar "state") (PVar "moduleName") (PVar "facts")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "binder")) (PVar "rest"))) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EBinOp "/=" (EVar "owner") (ELit (LString "")))) (EBinOp "/=" (EVar "owner") (EVar "moduleName"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "cross-module emission is not supported yet")))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate function name")))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "layoutFunction") (EVar "loc")) (EVar "clauses")) (arm (PCon "Err" (PVar "faults")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EVar "display") (EVar "faults"))))) (arm (PCon "Ok" (PVar "frame")) () (EApp (EVar "Ok") (EVar "frame"))))) (ELam ((PVar "frame")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveFrame") (EVar "state")) (EVar "name")) (EVar "frame"))) (ELam ((PVar "index")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ETuple (EVar "index") (EFieldAccess (EVar "frame") "argumentCount"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globalBinders")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "binder")) (EUnOp "!" (EFieldAccess (EVar "state") "globalBinders")))) (EApp (EVar "go") (EVar "rest"))))))))))))))) (EVar "go")))
(DTypeSig false "emitUnits" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "SelfRef")) (TyFun (TyApp (TyCon "List") (TyCon "FunctionUnit")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitUnits" ((PVar "state") (PVar "candidates")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "unit") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PCon "EmitFault" (PVar "origin") (PVar "message"))) (EApp (EApp (EVar "EmitFault") (EFieldAccess (EAnnot (EVar "unit") (TyCon "FunctionUnit")) "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "emitUnit") (EVar "state")) (EVar "candidates")) (EVar "unit")))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig true "emitObject" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject")))))))
(DFunDef false "emitObject" ((PVar "requirement") (PVar "moduleName")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitObjectWith") (EVar "False")) (EVar "PackedStarts")) (EApp (EApp (EVar "byName") (EVar "moduleName")) (EListLit))) (EListLit)) (EVar "requirement")) (EVar "moduleName")))
(DTypeSig true "emitProgramObject" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject")))))))
(DFunDef false "emitProgramObject" ((PVar "requirement") (PVar "moduleName")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitObjectWith") (EVar "True")) (EVar "PackedStarts")) (EApp (EApp (EVar "byName") (EVar "moduleName")) (EListLit))) (EListLit)) (EVar "requirement")) (EVar "moduleName")))
(DData Public "NativeSiteEncoding" () ((variant "PackedStarts" (ConPos)) (variant "ObjectRanges" (ConPos))) ())
(DTypeSig true "emitProgramObjectWithNatives" (TyFun (TyCon "NativeSiteEncoding") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject"))))))))))
(DFunDef false "emitProgramObjectWithNatives" ((PVar "sites") (PVar "nativeNames") (PVar "importedKeys") (PVar "requirement") (PVar "moduleName")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitObjectWith") (EVar "True")) (EVar "sites")) (EApp (EApp (EVar "byName") (EVar "moduleName")) (EVar "nativeNames"))) (EVar "importedKeys")) (EVar "requirement")) (EVar "moduleName")))
(DTypeSig true "emitProgramObjectLinked" (TyFun (TyCon "NativeSiteEncoding") (TyFun (TyApp (TyCon "List") (TyCon "NativeSelection")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject")))))))))
(DFunDef false "emitProgramObjectLinked" ((PVar "sites") (PVar "natives") (PVar "requirement") (PVar "moduleName") (PAs "cp" (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitObjectWith") (EVar "True")) (EVar "sites")) (ELam (PWild (PVar "binds")) (EApp (EVar "Ok") (ETuple (EVar "binds") (EVar "natives"))))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "LinkedInstance")) (EFieldAccess (EVar "i") "liKey")))) (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedInstances"))) (EVar "requirement")) (EVar "moduleName")) (EVar "cp")))
(DTypeSig false "byName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))))))
(DFunDef false "byName" ((PVar "moduleName") (PVar "names") (PVar "facts") (PVar "binds")) (EApp (EApp (EApp (EApp (EVar "partitionNativeBindings") (EVar "moduleName")) (EVar "facts")) (EVar "binds")) (EVar "names")))
(DTypeSig false "emitObjectWith" (TyFun (TyCon "Bool") (TyFun (TyCon "NativeSiteEncoding") (TyFun (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject")))))))))))
(DFunDef false "emitObjectWith" ((PVar "whole") (PVar "sites") (PVar "selectNatives") (PVar "importedKeys") (PVar "requirement") (PVar "moduleName") (PAs "cp" (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts"))) (PVar "plan")) (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EApp (EApp (EApp (EVar "validateForEmission") (EVar "VmBackend")) (EFieldAccess (EFieldAccess (EVar "plan") "externRequirements") "runtimeDomain")) (EVar "requirement")) (EVar "plan")) (EVar "cp"))) (DoExpr (EMatch (EFieldAccess (EVar "checked") "defects") (arm (PCons (PVar "defect") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (EApp (EVar "coreDefectMessage") (EVar "defect"))))) (arm (PList) () (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "checked") "externFindings"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (EApp (EVar "renderExternRefusal") (EFieldAccess (EVar "checked") "externFindings")))) (EBlock (DoLet false false (PVar "state") (EApp (EVar "newState") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "binderTypes")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PVar "row")) (EApp (EApp (EVar "addBinderRow") (EVar "row")) (EVar "table")))) (EVar "empty")) (EFieldAccess (EVar "facts") "factBinders")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectNatives") (EVar "facts")) (EVar "binds"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "localBinds") (PVar "natives")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "reserveTop") (EVar "whole")) (EVar "state")) (EVar "moduleName")) (EVar "facts")) (EVar "localBinds"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "reserveImplFrames") (EVar "state")) (EApp (EApp (EVar "omFromNames") (EVar "importedKeys")) (EVar "omEmpty"))) (EVar "impls")) (EVar "plan"))) (ELam ((PVar "implFrames")) (ELet false PWild (EApp (EApp (EVar "map") (ELam ((PVar "unit")) (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "BytecodeFunction") (EFieldAccess (EVar "unit") "index"))))) (EApp (EVar "orderedUnits") (EVar "state"))) (ELet false PWild (EApp (EApp (EVar "each") (EApp (EVar "reserveNativeReference") (EVar "state"))) (EVar "natives")) (ELet false PWild (EApp (EApp (EVar "reserveGlobalValues") (EVar "state")) (EVar "facts")) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Ok" (PVar "identity")) () (EApp (EVar "Ok") (EVar "identity"))) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (ELit (LString "invalid planned type identities"))))))) (ELam ((PVar "identity")) (ELet false (PVar "encode") (EMatch (EVar "sites") (arm (PCon "PackedStarts") () (EApp (EVar "packSite") (EVar "identity"))) (arm (PCon "ObjectRanges") () (ELam ((PVar "loc")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc"))) (DoExpr (EIf (EBinOp "==" (EVar "index") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "+" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 2))) (EBinOp "+" (EVar "siteFileShift") (EVar "siteFileBits"))) (EVar "index")))))))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nativeSites")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PVar "native")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EAnnot (EVar "native") (TyCon "NativeSelection")) "name")) (EVar "encode")) (EVar "table")))) (EVar "empty")) (EVar "natives"))) (ELet false (PVar "constructors") (EIf (EVar "whole") (EVar "reserveProgramConstructors") (EVar "reserveConstructors")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "constructors") (EVar "state")) (EVar "moduleName")) (EVar "facts")) (EFieldAccess (EVar "plan") "constructorFacts")) (EFieldAccess (EVar "identity") "types"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reserveRuntimeExterns") (EVar "state")) (EFieldAccess (EVar "plan") "externRequirements"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "reserveDictionaryTables") (EVar "state")) (EApp (EApp (EVar "omFromNames") (EVar "importedKeys")) (EVar "omEmpty"))) (EVar "facts")) (EVar "plan")) (EVar "implFrames"))) (ELam (PWild) (ELet false (PVar "units") (EApp (EVar "orderedUnits") (EVar "state")) (ELet false (PVar "candidates") (EApp (EApp (EApp (EVar "listLoopCandidates") (EFieldAccess (EVar "plan") "trmc")) (EVar "units")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "frame")) (EVar "frame"))) (EApp (EVar "toList") (EVar "implFrames")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitUnits") (EVar "state")) (EVar "candidates")) (EVar "units"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EIf (EVar "whole") (EVar "emitProgramInitializer") (EVar "emitInitializer")) (EVar "state")) (EVar "moduleName")) (EFieldAccess (EVar "plan") "globalInit"))) (ELam ((PVar "initializer")) (ELet false (PVar "object") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "BytecodeObject") (EVar "isaVersion")) (EVar "abiVersion")) (EVar "moduleName")) (EVar "None")) (EListLit)) (EListLit)) (EApp (EVar "orderedConstants") (EVar "state"))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "references")))) (EApp (EVar "M.values") (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "sites")))) (EVar "initializer")) (EMatch (EApp (EVar "validateObject") (EVar "object")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (EApp (EVar "display") (EVar "fault"))))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (EVar "object")))))))))))))))))))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "partitionNativeBindings" false) (mem "reserveNativeReference" false) (mem "NativeSelection" true))))
(DUse false (UseGroup ("backend" "bc_emit_dicts") ((mem "Apply" true) (mem "Operands" true) (mem "emitConstrained" false) (mem "emitMethod" false) (mem "noOperands" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "reserveImplFrames" false) (mem "reserveDictionaryTables" false))))
(DUse false (UseGroup ("backend" "bc_emit_extern") ((mem "reserveRuntimeExterns" false))))
(DUse false (UseGroup ("backend" "bc_emit_globals") ((mem "reserveGlobalValues" false) (mem "emitInitializer" false) (mem "emitProgramInitializer" false))))
(DUse false (UseGroup ("backend" "bc_emit_bindings") ((mem "emitRecursiveValue" false) (mem "emitGroupValues" false))))
(DUse false (UseGroup ("backend" "bc_emit_match") ((mem "emitDecision" false) (mem "emitOrdered" false))))
(DUse false (UseGroup ("backend" "bc_emit_pattern") ((mem "emitPattern" false) (mem "emitParameter" false) (mem "patternCanFail" false))))
(DUse false (UseGroup ("backend" "bc_emit_data") ((mem "reserveConstructors" false) (mem "reserveProgramConstructors" false) (mem "constructorFunction" false) (mem "constructorInfo" false) (mem "consFunction" false))))
(DUse false (UseGroup ("backend" "bc_emit_prim") ((mem "ScalarOp" true) (mem "binaryFramed" false) (mem "unaryFramed" false) (mem "appendFramed" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "addBinderRow" false))))
(DUse false (UseGroup ("backend" "bc_emit_range") ((mem "emitListRange" false) (mem "emitArrayRange" false))))
(DUse false (UseGroup ("backend" "bc_emit_trmc") ((mem "listLoopCandidates" false) (mem "supportsListFrame" false) (mem "emitListTail" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "FramedClause" false) (mem "FunctionFrame" false) (mem "FrameRead" false) (mem "FrameAccess" true) (mem "SlotBinding" false) (mem "Capture" false) (mem "ChildRole" true) (mem "BindingSite" true) (mem "layoutFunction" false))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true) (mem "assemble" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" true) (mem "FunctionCode" true) (mem "Reference" true))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "isaVersion" false))))
(DUse false (UseGroup ("backend" "bc_validate") ((mem "validateObject" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false) (mem "siteFileShift" false) (mem "siteFileBits" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "packSite" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "validateForEmission" false) (mem "coreDefectMessage" false) (mem "renderExternRefusal" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Lit" true) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeCtorId" true) (mem "namedRuntimeCtor" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CStmt" true) (mem "CField" true) (mem "CallSite" true) (mem "CallMode" true) (mem "originModule" false) (mem "DeclFacts" false) (mem "siteSentinelName" false) (mem "LinkedInstance" true) (mem "isRuntimeBoundHead" false) (mem "runtimeBoundKind" false))))
(DUse false (UseAlias ("set") "Labels"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omFromNames" false) (mem "omEmpty" false))))
(DTypeSig false "child" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "ChildRole") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "FramedNode"))))))
(DFunDef false "child" ((PVar "output") (PVar "node") (PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing framed child")))) (clause ((PCons (PTuple (PVar "role") (PVar "value")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "role") (EVar "wanted")) (EApp (EVar "Ok") (EVar "value")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EFieldAccess (EVar "node") "children"))))
(DTypeSig false "emitChild" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "ChildRole") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitChild" ((PVar "state") (PVar "output") (PVar "node") (PVar "role")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "role"))) (ELam ((PVar "value")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "value")))))
(DTypeSig false "rawAccess" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FrameAccess") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "rawAccess" ((PVar "output") (PCon "LocalSlot" (PVar "slot"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))))
(DFunDef false "rawAccess" ((PVar "output") (PCon "CaptureSlot" (PVar "slot"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 96))) (EListLit (EVar "slot")))))
(DFunDef false "rawAccess" ((PVar "output") (PCon "GlobalName" PWild)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "a capture cannot name an unresolved global"))))
(DTypeSig false "emitRead" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitRead" ((PVar "state") (PVar "output") (PVar "read")) (EMatch (EFieldAccess (EVar "read") "access") (arm (PCon "GlobalName" (PVar "name")) () (EApp (EApp (EApp (EVar "emitGlobalRead") (EVar "state")) (EVar "output")) (EVar "name"))) (arm (PVar "access") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rawAccess") (EVar "output")) (EVar "access"))) (ELam (PWild) (EApp (EVar "Ok") (EIf (EFieldAccess (EVar "read") "cell") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 9))) (EListLit)) (ELit LUnit))))))))
(DTypeSig false "emitGlobalRead" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitGlobalRead" ((PVar "state") (PVar "output") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants"))) (arm (PCon "Some" (PTuple (PVar "opcode") (PVar "operands"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "emitOrdinaryGlobal") (EVar "state")) (EVar "output")) (EVar "name")))))
(DTypeSig false "emitOrdinaryGlobal" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitOrdinaryGlobal" ((PVar "state") (PVar "output") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))) (arm (PCon "Some" (PVar "index")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 5))) (EListLit (EMethodRef "index"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (arm (PCon "Some" (PTuple (PVar "index") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EMethodRef "index") (ELit (LInt 0)))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "constructorInfo") (EVar "state")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "constant") (PLit (LInt 0)))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 11))) (EListLit (EVar "constant") (ELit (LInt 0)))))) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "constructorFunction") (EVar "state")) (EVar "name")) (EVar "constant")) (EVar "arity"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EMethodRef "index") (ELit (LInt 0)))))))) (arm (PCon "None") () (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PCon "RuntimeTrue")) () (EApp (EApp (EApp (EVar "emitBool") (EVar "state")) (EVar "output")) (EVar "True"))) (arm (PCon "Some" (PCon "RuntimeFalse")) () (EApp (EApp (EApp (EVar "emitBool") (EVar "state")) (EVar "output")) (EVar "False"))) (arm (PCon "Some" (PCon "RuntimeNil")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 14))) (EListLit)))) (arm (PCon "Some" (PCon "RuntimeCons")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "consFunction") (EVar "state"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EMethodRef "index") (ELit (LInt 0)))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "unresolved global: ")) (EVar "name"))))))))))))
(DTypeSig false "emitBool" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitBool" ((PVar "state") (PVar "output") (PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LBool") (EVar "value")))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EMethodRef "index")))))))
(DTypeSig false "emitMany" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitMany" ((PVar "state")) (EApp (EVar "emitManyWith") (EApp (EVar "emitExpr") (EVar "state"))))
(DTypeSig false "emitManyWith" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitManyWith" ((PVar "emit") (PVar "output")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "base") (PCons (PTuple PWild (PVar "value")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emit") (ERecordUpdate (EVar "output") ((fa "stackBase" (EVar "base"))))) (EVar "value"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "base") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EVar "go") (EFieldAccess (EVar "output") "stackBase"))))
(DTypeSig false "emitCaptures" (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "Capture")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "emitCaptures" ((PVar "output")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "capture") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rawAccess") (EVar "output")) (EFieldAccess (EAnnot (EVar "capture") (TyCon "Capture")) "source"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig false "storePattern" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "storePattern" ((PVar "state") (PVar "output") (PVar "pattern") (PVar "bindings")) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitPattern") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam (PWild) (EIf (EApp (EVar "patternCanFail") (EVar "pattern")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "freshLabel") (EVar "output"))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "done")))))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "failed")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 28))) (EListLit (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done")))))) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "patternBindings" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "SlotBinding"))))))
(DFunDef false "patternBindings" ((PVar "output") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "bindings") (arm (PList (PTuple (PCon "PatternSite") (PVar "bindings"))) () (EApp (EVar "Ok") (EVar "bindings"))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing let-pattern frame bindings"))))))
(DTypeSig false "emitLet" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "Pat") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitLet" ((PVar "state") (PVar "output") (PVar "node") (PVar "pattern")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LetRhs"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "patternBindings") (EVar "output")) (EVar "node"))) (ELam ((PVar "bindings")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "storePattern") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LetBody")))))))))
(DTypeSig false "emitIf" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitIf" ((PVar "state") (PVar "output") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Condition"))) (ELam (PWild) (ELet false (PVar "no") (EApp (EVar "freshLabel") (EVar "output")) (ELet false (PVar "done") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "no"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "ThenBranch"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "done"))))) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "no"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "ElseBranch"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done"))))))))))))))))
(DTypeSig false "emitClosure" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FunctionFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitClosure" ((PVar "state") (PVar "output") (PVar "frame")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "frameIndex") (EVar "state")) (EFieldAccess (EFieldAccess (EVar "output") "unit") "owner")) (EFieldAccess (EVar "frame") "identity"))) (ELam ((PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitCaptures") (EVar "output")) (EFieldAccess (EVar "frame") "captures"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EMethodRef "index") (EApp (EMethodRef "length") (EFieldAccess (EVar "frame") "captures"))))))))))
(DTypeSig false "emitLambda" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitLambda" ((PVar "state") (PVar "output") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "functions") (arm (PList (PTuple (PLit (LInt 0)) (PVar "frame"))) () (EApp (EApp (EApp (EVar "emitClosure") (EVar "state")) (EVar "output")) (EVar "frame"))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing lambda frame"))))))
(DTypeSig false "boundOpcode" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Int"))))
(DFunDef false "boundOpcode" ((PVar "name") (PVar "tail")) (EMatch (ETuple (EApp (EVar "runtimeBoundKind") (EVar "name")) (EVar "tail")) (arm (PTuple (PCon "Some" (PLit (LInt 3))) (PCon "False")) () (ELit (LInt 117))) (arm (PTuple (PCon "Some" (PLit (LInt 3))) (PCon "True")) () (ELit (LInt 118))) (arm (PTuple (PCon "Some" (PLit (LInt 2))) (PCon "False")) () (ELit (LInt 115))) (arm (PTuple (PCon "Some" (PLit (LInt 2))) (PCon "True")) () (ELit (LInt 116))) (arm (PTuple (PCon "Some" (PLit (LInt 1))) (PCon "False")) () (ELit (LInt 102))) (arm (PTuple (PCon "Some" (PLit (LInt 1))) (PCon "True")) () (ELit (LInt 104))) (arm (PTuple PWild (PCon "False")) () (ELit (LInt 101))) (arm (PTuple PWild (PCon "True")) () (ELit (LInt 103)))))
(DTypeSig false "emitCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "CallSite") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitCall" ((PVar "state") (PVar "output") (PVar "node") (PCon "CallSite" (PVar "mode") (PVar "requestedTail") (PVar "loc"))) (ELet false (PVar "tail") (EBinOp "&&" (EVar "requestedTail") (EFieldAccess (EVar "output") "allowTailCalls")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "AppHead"))) (ELam ((PVar "head")) (ELet false (PVar "args") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "role") PWild)) (EBinOp "/=" (EVar "role") (EVar "AppHead")))) (EFieldAccess (EVar "node") "children")) (EMatch (EFieldAccess (EVar "head") "source") (arm (PCon "CVar" (PVar "name") PWild) ((GBool (EApp (EVar "isRuntimeBoundHead") (EVar "name")))) (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "args")) (ELit (LInt 2))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "file bound requires a grant and thunk"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EApp (EApp (EVar "boundOpcode") (EVar "name")) (EVar "tail"))) (EListLit))))))) (arm (PCon "CMethod" (PVar "name") (PVar "evidence")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "head")) (EVar "name")) (EVar "evidence")) (EApp (EApp (EApp (EVar "callOperands") (EApp (EVar "emitExpr") (EVar "state"))) (EVar "output")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "callApply") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail")))) (arm (PCon "CDict" PWild (PVar "routes")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConstrained") (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "head")) (EVar "routes")) (EApp (EApp (EApp (EVar "callOperands") (EApp (EApp (EVar "emitArgumentOf") (EVar "state")) (EApp (EVar "globalCallee") (EVar "head")))) (EVar "output")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "callApply") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOrdinaryCall") (EVar "state")) (EVar "output")) (EVar "head")) (EVar "args")) (EVar "mode")) (EVar "tail")) (EVar "loc")))))))))
(DTypeSig false "callApply" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyCon "Apply"))))))
(DFunDef false "callApply" ((PVar "state") (PVar "output") (PVar "loc") (PVar "tail")) (EApp (EApp (EVar "Apply") (EApp (EApp (EApp (EApp (EVar "emitDynamicCall") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "emitExactCall") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail")))))
(DTypeSig false "emitExactCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "emitExactCall" ((PVar "state") (PVar "output") (PVar "loc") (PVar "tail") (PVar "index") (PVar "count")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc"))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 33)) (ELit (LInt 29)))) (EListLit (EMethodRef "index") (EDictApp "count"))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 112)) (ELit (LInt 111)))) (EListLit (EMethodRef "index") (EDictApp "count") (EVar "site")))))))
(DTypeSig false "emitDynamicCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitDynamicCall" ((PVar "state") (PVar "output") (PVar "loc") (PVar "tail") (PVar "count")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc"))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 34)) (ELit (LInt 32)))) (EListLit (EDictApp "count"))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 110)) (ELit (LInt 109)))) (EListLit (EDictApp "count") (EVar "site")))))))
(DTypeSig false "callOperands" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyCon "Operands")))))
(DFunDef false "callOperands" ((PVar "emit") (PVar "output") (PVar "args")) (ERecordCreate "Operands" ((fa "count" (EApp (EMethodRef "length") (EVar "args"))) (fa "push" (ELam ((PVar "beneath")) (EApp (EApp (EApp (EVar "emitManyWith") (EVar "emit")) (ERecordUpdate (EVar "output") ((fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (EVar "beneath")))))) (EVar "args")))))))
(DTypeSig false "globalCallee" (TyFun (TyCon "FramedNode") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "globalCallee" ((PVar "head")) (EMatch (EFieldAccess (EVar "head") "reads") (arm (PCons (PVar "callee") PWild) () (EMatch (EFieldAccess (EVar "callee") "access") (arm (PCon "GlobalName" (PVar "name")) () (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None")))) (arm (PList) () (EVar "None"))))
(DTypeSig false "emitArgumentOf" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitArgumentOf" ((PVar "state") (PVar "callee")) (EMatch (EApp (EApp (EMethodRef "andThen") (EVar "callee")) (ELam ((PVar "name")) (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "nativeSites"))))) (arm (PCon "Some" (PVar "pack")) () (EApp (EApp (EVar "emitPackedArgument") (EVar "state")) (EVar "pack"))) (arm (PCon "None") () (EApp (EVar "emitExpr") (EVar "state")))))
(DTypeSig false "emitOrdinaryCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyFun (TyCon "CallMode") (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitOrdinaryCall" ((PVar "state") (PVar "output") (PVar "head") (PVar "args") (PVar "mode") (PVar "tail") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "builtInPlace") (EVar "state")) (EVar "head")) (EApp (EMethodRef "length") (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "opcode") (PVar "operands"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFunctionCall") (EVar "state")) (EVar "output")) (EVar "head")) (EVar "args")) (EVar "mode")) (EVar "tail")) (EVar "loc")))))
(DTypeSig false "builtInPlace" (TyFun (TyCon "EmitState") (TyFun (TyCon "FramedNode") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "builtInPlace" ((PVar "state") (PVar "head") (PVar "count")) (EMatch (ETuple (EFieldAccess (EVar "head") "source") (EFieldAccess (EVar "head") "reads")) (arm (PTuple (PCon "CVar" PWild PWild) (PList (PVar "read"))) () (EMatch (EFieldAccess (EVar "read") "access") (arm (PCon "GlobalName" (PVar "name")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EDictApp "count") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants"))))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))))) (EMatch (EApp (EApp (EVar "constructorInfo") (EVar "state")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) () (EIf (EBinOp "==" (EVar "arity") (EDictApp "count")) (EApp (EVar "Some") (ETuple (ELit (LInt 11)) (EListLit (EVar "constant") (EVar "arity")))) (EVar "None"))) (arm (PCon "None") () (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "name")) (arm (PCon "Some" (PCon "RuntimeCons")) ((GBool (EBinOp "==" (EDictApp "count") (ELit (LInt 2))))) (EApp (EVar "Some") (ETuple (ELit (LInt 13)) (EListLit)))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "emitFunctionCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyFun (TyCon "CallMode") (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitFunctionCall" ((PVar "state") (PVar "output") (PVar "head") (PVar "args") (PVar "mode") (PVar "tail") (PVar "loc")) (EBlock (DoLet false false (PVar "count") (EApp (EMethodRef "length") (EVar "args"))) (DoLet false false (PVar "direct") (EMatch (ETuple (EFieldAccess (EVar "head") "source") (EFieldAccess (EVar "head") "reads")) (arm (PTuple (PCon "CVar" PWild PWild) (PList (PVar "read"))) () (EMatch (EFieldAccess (EVar "read") "access") (arm (PCon "GlobalName" (PVar "name")) () (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (arm (PCon "Some" (PAs "target" (PTuple PWild (PVar "arity")))) ((GBool (EBinOp ">" (EVar "arity") (ELit (LInt 0))))) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "target")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "emitArgs") (EApp (EVar "emitManyWith") (EApp (EApp (EVar "emitArgumentOf") (EVar "state")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "direct"))))) (DoLet false false (PVar "resolvedMode") (EMatch (ETuple (EVar "direct") (EVar "mode")) (arm (PTuple (PCon "Some" (PTuple PWild (PTuple PWild (PVar "arity")))) (PCon "CallDynamic")) ((GBool (EBinOp "==" (EDictApp "count") (EVar "arity")))) (EVar "CallExact")) (arm PWild () (EVar "mode")))) (DoLet false false (PVar "directCall") (ELam ((PVar "opcode") (PVar "located") (PVar "index")) (EBlock (DoLet false false (PVar "site") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc"))) (DoLet false false (PVar "operands") (EListLit (EMethodRef "index") (EDictApp "count"))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "located")) (EBinOp "++" (EVar "operands") (EListLit (EVar "site"))))))))) (DoLet false false (PVar "indexRead") (EMatch (ETuple (EVar "direct") (EVar "args")) (arm (PTuple (PCon "Some" (PTuple (PVar "name") (PTuple PWild (PLit (LInt 3))))) (PList (PTuple PWild (PVar "site")) (PVar "array") (PVar "index"))) ((GBool (EBinOp "==" (EVar "name") (EVar "coreArrayIndexAt")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "at")) (ETuple (EVar "at") (EListLit (EVar "array") (EMethodRef "index"))))) (EApp (EApp (EVar "indexReadSite") (EVar "state")) (EVar "site")))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (ETuple (EVar "indexRead") (EVar "direct") (EVar "resolvedMode")) (arm (PTuple (PCon "Some" (PTuple (PVar "site") (PVar "operands"))) PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EVar "operands"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 114))) (EListLit (EVar "site"))))))) (arm (PTuple PWild (PCon "Some" (PTuple PWild (PTuple (PVar "index") (PVar "arity")))) (PCon "CallExact")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitArgs") (EVar "output")) (EVar "args"))) (ELam (PWild) (EMatch (EApp (EApp (EVar "M.get") (EMethodRef "index")) (EUnOp "!" (EFieldAccess (EVar "state") "inlineOpcodes"))) (arm (PCon "Some" (PTuple (PVar "opcode") (PVar "operands"))) ((GBool (EBinOp "==" (EVar "arity") (EDictApp "count")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")))) (arm PWild () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "directCall") (EIf (EVar "tail") (ELit (LInt 33)) (ELit (LInt 29)))) (EIf (EVar "tail") (ELit (LInt 112)) (ELit (LInt 111)))) (EMethodRef "index")))))))) (arm (PTuple PWild (PCon "Some" (PTuple PWild (PTuple (PVar "index") PWild))) (PCon "CallPartial" PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitArgs") (EVar "output")) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 30))) (EListLit (EMethodRef "index") (EDictApp "count"))))))) (arm (PTuple PWild (PCon "Some" (PTuple PWild (PTuple (PVar "index") PWild))) (PCon "CallOver" PWild)) ((GBool (EApp (EVar "not") (EVar "tail")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitArgs") (EVar "output")) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "directCall") (ELit (LInt 31))) (ELit (LInt 113))) (EMethodRef "index")))))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "head"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitArgs") (ERecordUpdate (EVar "output") ((fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (ELit (LInt 1))))))) (EVar "args"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "emitDynamicCall") (EVar "state")) (EVar "output")) (EVar "loc")) (EVar "tail")) (EDictApp "count"))))))))))))
(DTypeSig false "coreArrayIndexAt" (TyCon "String"))
(DFunDef false "coreArrayIndexAt" () (EApp (EApp (EVar "encodePair") (EVar "preludeModuleId")) (ELit (LString "arrayIndexAt"))))
(DTypeSig false "indexReadSite" (TyFun (TyCon "EmitState") (TyFun (TyCon "FramedNode") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "indexReadSite" ((PVar "state") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "source") (arm (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LString" (PVar "file"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "column"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endColumn")))) PWild) ((GBool (EBinOp "==" (EVar "name") (EVar "siteSentinelName")))) (EApp (EVar "Some") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "emitPackedArgument" (TyFun (TyCon "EmitState") (TyFun (TyFun (TyCon "Loc") (TyCon "Int")) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitPackedArgument" ((PVar "state") (PVar "pack") (PVar "output") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "source") (arm (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LString" (PVar "file"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "column"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endColumn")))) (PVar "site")) ((GBool (EBinOp "==" (EVar "name") (EVar "siteSentinelName")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitSiteSentinel") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site")) (ELam (PWild) (EApp (EVar "pack") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn")))))) (arm PWild () (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "node")))))
(DTypeSig false "consValues" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "consValues" ((PVar "output") (PVar "count")) (EIf (EBinOp ">" (EDictApp "count") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 13))) (EListLit))) (DoExpr (EApp (EApp (EVar "consValues") (EVar "output")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))))) (ELit LUnit)))
(DTypeSig false "emitBlock" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitBlock" ((PVar "state") (PVar "output") (PVar "node")) (ELetGroup ((lgb "start" (clause ((PVar "statements")) (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "statements")) (EFieldAccess (EVar "node") "children")) (EFieldAccess (EVar "node") "bindings")))) (lgb "unit" (clause ((PLit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EVar "LUnit"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EMethodRef "index")))))))) (lgb "go" (clause (PWild (PList) (PList) (PList)) (EApp (EVar "unit") (ELit LUnit))) (clause ((PVar "i") (PCons (PVar "statement") (PVar "rest")) (PCons (PTuple (PCon "StatementValue" (PVar "j")) (PVar "value")) (PVar "children")) (PCons (PTuple (PCon "StatementSite" (PVar "k")) (PVar "bindings")) (PVar "moreBindings"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "i") (EVar "j")) (EBinOp "/=" (EVar "i") (EVar "k"))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "misordered block frame"))) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "statement") (arm (PCon "CSLet" (PCon "True") (PVar "pattern") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "emitRecursiveValue") (EApp (EApp (EVar "emitExpr") (EVar "state")) (ERecordUpdate (EVar "output") ((fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (ELit (LInt 1)))))))) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "value"))) (arm PWild () (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "value"))))) (ELam (PWild) (EMatch (EVar "statement") (arm (PCon "CSExpr" PWild) () (EIf (EApp (EMethodRef "isEmpty") (EVar "rest")) (EApp (EVar "Ok") (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "children")) (EVar "moreBindings")))))) (arm (PCon "CSLet" (PVar "recursive") (PVar "pattern") PWild) () (EApp (EApp (EVar "$core.andThen") (EIf (EVar "recursive") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EApp (EApp (EVar "storePattern") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "children")) (EVar "moreBindings"))))) (arm (PCon "CSAssign" PWild PWild) () (EMatch (EVar "bindings") (arm (PList (PVar "binding")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EFieldAccess (EVar "binding") "slot")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "children")) (EVar "moreBindings"))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing assignment frame binding"))))))))))) (clause (PWild PWild PWild PWild) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "incomplete block frame")))))) (EVar "start")))
(DTypeSig false "emitRecord" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitRecord" ((PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "fields")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors"))) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) ((GBool (EBinOp "==" (EVar "arity") (EApp (EMethodRef "length") (EVar "fields"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "node") "children"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 11))) (EListLit (EVar "constant") (EVar "arity"))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "record has no matching constructor metadata"))))))
(DTypeSig false "saveUpdates" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))))))
(DFunDef false "saveUpdates" ((PVar "state") (PVar "output")) (ELetGroup ((lgb "go" (clause ((PList) (PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PCon "CField" PWild (PVar "ordinal") PWild) (PVar "fields")) (PCons (PTuple (PCon "FieldValue" PWild) (PVar "value")) (PVar "children"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "value"))) (ELam (PWild) (ELet false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "fields")) (EVar "children"))) (ELam ((PVar "rest")) (EApp (EVar "Ok") (EBinOp "::" (ETuple (EVar "ordinal") (EVar "slot")) (EVar "rest")))))))))) (clause (PWild PWild) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "record update frame disagrees with fields")))))) (EVar "go")))
(DTypeSig false "rebuildFields" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "rebuildFields" ((PVar "output") (PVar "base") (PVar "arity") (PVar "updates")) (ELetGroup ((lgb "go" (clause ((PVar "ordinal")) (EIf (EBinOp "<" (EVar "ordinal") (EVar "arity")) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "ordinal")) (EVar "updates")) (arm (PCon "Some" (PVar "slot")) () (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "base")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 16))) (EListLit (EVar "ordinal")))))))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "ordinal") (ELit (LInt 1)))))) (ELit LUnit))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "emitUpdate" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "emitUpdate" ((PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "fields") (PVar "variant")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors"))) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) ((GBool (EApp (EApp (EDictApp "all") (ELam ((PCon "CField" PWild (PVar "ordinal") PWild)) (EBinOp "&&" (EBinOp ">=" (EVar "ordinal") (ELit (LInt 0))) (EBinOp "<" (EVar "ordinal") (EVar "arity"))))) (EVar "fields")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Receiver"))) (ELam (PWild) (ELet false (PVar "base") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "base"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "saveUpdates") (EVar "state")) (EVar "output")) (EVar "fields")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "role") PWild)) (EBinOp "/=" (EVar "role") (EVar "Receiver")))) (EFieldAccess (EVar "node") "children")))) (ELam ((PVar "updates")) (ELet false PWild (EIf (EVar "variant") (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "base")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 18))) (EListLit (EVar "constant") (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit)))) (ELit LUnit)) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "rebuildFields") (EVar "output")) (EVar "base")) (EVar "arity")) (EApp (EVar "M.fromList") (EVar "updates"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 11))) (EListLit (EVar "constant") (EVar "arity"))))))))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "update has no matching constructor metadata"))))))
(DTypeSig false "guardScope" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "CExpr") (TyCon "FunctionEmit"))))
(DFunDef false "guardScope" ((PVar "output") (POr (PCon "CVar" PWild PWild) (PCon "CApp" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CBlock" PWild) (PCon "CDecision" PWild PWild PWild))) (EVar "output"))
(DFunDef false "guardScope" ((PVar "output") (POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EVar "None")))))
(DFunDef false "guardScope" ((PVar "output") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "guardScope") (EVar "output")) (EVar "e")))
(DTypeSig false "dropPending" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "dropPending" ((PVar "output") (PVar "count")) (EIf (EBinOp ">" (EDictApp "count") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit))) (DoExpr (EApp (EApp (EVar "dropPending") (EVar "output")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))))) (ELit LUnit)))
(DTypeSig false "emitFallthrough" (TyFun (TyCon "FunctionEmit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))
(DFunDef false "emitFallthrough" ((PVar "output")) (EApp (EVar "Ok") (EMatch (EFieldAccess (EVar "output") "fallthroughTarget") (arm (PCon "Some" (PVar "target")) () (EBlock (DoExpr (EApp (EApp (EVar "dropPending") (EVar "output")) (EFieldAccess (EVar "output") "stackBase"))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "target")))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 27))) (EListLit (ELit (LInt 0))))))))
(DTypeSig false "emitSentinelCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "CallSite") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitSentinelCall" ((PVar "state") (PVar "output") (PVar "node") (PVar "site")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "AppHead"))) (ELam ((PVar "head")) (EMatch (EFieldAccess (EVar "head") "reads") (arm (PList (PVar "read")) ((GBool (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "read") "access") (EApp (EVar "GlobalName") (EVar "fallthroughName"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "fallthroughName")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))))))) (EApp (EVar "emitFallthrough") (EVar "output"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitCall") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site")))))))
(DTypeSig false "emitSiteSentinel" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "CallSite") (TyFun (TyFun (TyCon "Unit") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitSiteSentinel" ((PVar "state") (PVar "output") (PVar "node") (PVar "site") (PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "AppHead"))) (ELam ((PVar "head")) (EMatch (EFieldAccess (EVar "head") "reads") (arm (PList (PVar "read")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "read") "access") (EApp (EVar "GlobalName") (EVar "siteSentinelName"))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "siteSentinelName")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "siteSentinelName")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "siteSentinelName")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants"))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (EApp (EVar "value") (ELit LUnit))))) (ELam ((PVar "constant")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "constant"))))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitCall") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site")))))))
(DTypeSig false "emitExpr" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitExpr" ((PVar "state") (PVar "output") (PVar "node")) (EApp (EApp (EApp (EVar "emitFramed") (EVar "state")) (EApp (EApp (EVar "guardScope") (EVar "output")) (EFieldAccess (EVar "node") "source"))) (EVar "node")))
(DTypeSig false "emitFramed" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitFramed" ((PVar "state") (PVar "output") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "source") (arm (PCon "CLit" (PVar "value")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EVar "value"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EMethodRef "index"))))))) (arm (PCon "CVar" PWild PWild) () (EMatch (EFieldAccess (EVar "node") "reads") (arm (PList (PVar "read")) () (EApp (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output")) (EVar "read"))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "variable has no unique framed read")))))) (arm (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LUnit"))) (PVar "site")) ((GBool (EBinOp "==" (EVar "name") (EVar "fallthroughName")))) (EApp (EApp (EApp (EApp (EVar "emitSentinelCall") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site"))) (arm (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PList (PCon "CLit" (PCon "LString" (PVar "file"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "column"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endColumn")))) (PVar "site")) ((GBool (EBinOp "==" (EVar "name") (EVar "siteSentinelName")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitSiteSentinel") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site")) (ELam (PWild) (EApp (EApp (EVar "sourceSite") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn")))))) (arm (PCon "CApp" PWild PWild (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "emitCall") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "site"))) (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EApp (EVar "emitLambda") (EVar "state")) (EVar "output")) (EVar "node"))) (arm (PCon "CLet" (PCon "False") (PVar "pattern") PWild PWild) () (EApp (EApp (EApp (EApp (EVar "emitLet") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "pattern"))) (arm (PCon "CLet" (PCon "True") (PVar "pattern") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "LetRhs"))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "patternBindings") (EVar "output")) (EVar "node"))) (ELam ((PVar "bindings")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitRecursiveValue") (EApp (EApp (EVar "emitExpr") (EVar "state")) (ERecordUpdate (EVar "output") ((fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (ELit (LInt 1)))))))) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "value"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LetBody"))))))))) (arm (PCon "CLetGroup" (PVar "binds") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupValues") (EApp (EApp (EVar "emitExpr") (EVar "state")) (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EVar "None")) (fa "stackBase" (EBinOp "+" (EFieldAccess (EVar "output") "stackBase") (ELit (LInt 1)))))))) (EApp (EApp (EVar "emitClosure") (EVar "state")) (EVar "output"))) (EVar "output")) (EVar "node")) (EVar "binds"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LetBody"))))) (arm (PCon "CIf" PWild PWild PWild) () (EApp (EApp (EApp (EVar "emitIf") (EVar "state")) (EVar "output")) (EVar "node"))) (arm (PCon "CTuple" (PVar "values")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "node") "children"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 12))) (EListLit (EApp (EMethodRef "length") (EVar "values")))))))) (arm (PCon "CList" (PVar "values")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "node") "children"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 14))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EVar "consValues") (EVar "output")) (EApp (EMethodRef "length") (EVar "values")))))))) (arm (PCon "CArray" (PVar "values")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "node") "children"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 15))) (EListLit (EApp (EMethodRef "length") (EVar "values")))))))) (arm (PCon "CMatch" PWild (PVar "arms")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Scrutinee"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitOrdered") (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms"))))) (arm (PCon "CDecision" PWild (PVar "arms") (PVar "tree")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Scrutinee"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecision") (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms")) (EVar "tree"))))) (arm (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 13))) (EListLit)))))))) (arm (PCon "CBinPrim" (PLit (LString "++")) PWild PWild (PVar "tag") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam ((PVar "leftNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam ((PVar "rightNode")) (EMatch (EFieldAccess (EVar "leftNode") "source") (arm (PCon "CList" (PCons PWild PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitMany") (EVar "state")) (EVar "output")) (EFieldAccess (EVar "leftNode") "children"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitExpr") (EVar "state")) (EVar "output")) (EVar "rightNode"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "consValues") (EVar "output")) (EApp (EMethodRef "length") (EFieldAccess (EVar "leftNode") "children"))))))))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "appendFramed") (EVar "state")) (EVar "tag")) (EVar "leftNode")) (EVar "rightNode"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "opcode") (PVar "operands")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands")))))))))))))))))) (arm (PCon "CBinPrim" (PVar "op") PWild PWild (PVar "tag") (PVar "site")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam ((PVar "leftNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam ((PVar "rightNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "binaryFramed") (EVar "state")) (EVar "op")) (EVar "tag")) (EVar "leftNode")) (EVar "rightNode"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "opcode") (PVar "kind") (PVar "checked")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "LeftOperand"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RightOperand"))) (ELam (PWild) (ELet false (PVar "operands") (EIf (EVar "checked") (EListLit (EVar "kind") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "site"))) (EListLit (EVar "kind"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands"))))))))))))))))) (arm (PCon "CUnOp" (PVar "op") PWild (PVar "tag") (PVar "loc")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "UnaryOperand"))) (ELam ((PVar "valueNode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "unaryFramed") (EVar "state")) (EVar "op")) (EVar "tag")) (EVar "valueNode"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "opcode") (PVar "operands")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "UnaryOperand"))) (ELam (PWild) (ELet false (PVar "located") (EMatch (EVar "operands") (arm (PList (PVar "kind") PWild) () (EListLit (EVar "kind") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc")))) (arm PWild () (EVar "operands"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "located"))))))))))))) (arm (PCon "CRecord" (PVar "name") (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitRecord") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "fields"))) (arm (PCon "CFieldAccess" PWild (PLit (LString "value")) (PLit (LString "")) (PVar "ordinal")) ((GBool (EBinOp "==" (EVar "ordinal") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Receiver"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 9))) (EListLit)))))) (arm (PCon "CFieldAccess" PWild PWild (PVar "name") (PVar "ordinal")) () (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "constructors"))) (arm (PCon "Some" (PTuple PWild (PVar "arity"))) ((GBool (EBinOp "&&" (EBinOp ">=" (EVar "ordinal") (ELit (LInt 0))) (EBinOp "<" (EVar "ordinal") (EVar "arity"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "Receiver"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 16))) (EListLit (EVar "ordinal"))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "field has no matching record metadata")))))) (arm (PCon "CRecordUpdate" (PVar "name") PWild (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUpdate") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "fields")) (EVar "False"))) (arm (PCon "CVariantUpdate" (PVar "name") PWild (PVar "fields")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUpdate") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "fields")) (EVar "True"))) (arm (PCon "CRangeList" PWild PWild (PVar "inclusive")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RangeStart"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RangeEnd"))) (ELam (PWild) (EApp (EApp (EApp (EVar "emitListRange") (EVar "state")) (EVar "output")) (EVar "inclusive"))))))) (arm (PCon "CRangeArray" PWild PWild (PVar "inclusive")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RangeStart"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitChild") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "RangeEnd"))) (ELam (PWild) (EApp (EApp (EApp (EVar "emitArrayRange") (EVar "state")) (EVar "output")) (EVar "inclusive"))))))) (arm (PCon "CBlock" (PVar "statements")) () (EApp (EApp (EApp (EApp (EVar "emitBlock") (EVar "state")) (EVar "output")) (EVar "node")) (EVar "statements"))) (arm (PCon "CMethod" (PVar "name") (PVar "evidence")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "noOperands")) (EApp (EVar "valueApply") (EVar "output")))) (arm (PCon "CDict" PWild (PVar "routes")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConstrained") (EApp (EApp (EVar "emitRead") (EVar "state")) (EVar "output"))) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "routes")) (EVar "noOperands")) (EApp (EVar "valueApply") (EVar "output")))) (arm (PCon "CStatic" PWild) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "static marker survived framing"))))))
(DTypeSig false "valueApply" (TyFun (TyCon "FunctionEmit") (TyCon "Apply")))
(DFunDef false "valueApply" ((PVar "output")) (EApp (EApp (EVar "Apply") (ELam ((PVar "count")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 32))) (EListLit (EDictApp "count"))))) (EVar "None")))
(DTypeSig false "parameters" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "SlotBinding"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "parameters" ((PVar "state") (PVar "output") (PVar "failed") (PVar "patterns") (PVar "bindings")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "slot") (PCons (PTuple (PVar "pattern") (PVar "names")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitParameter") (EVar "state")) (EVar "output")) (EVar "slot")) (EVar "pattern")) (EVar "names")) (EVar "failed"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "slot") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EApp (EVar "zip") (EVar "patterns")) (EVar "bindings")))))
(DTypeSig false "emitClause" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "FramedClause") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitClause" ((PVar "emitBody") (PVar "state") (PVar "output") (PVar "failed") (PVar "clause")) (EBlock (DoLet false false (PCon "CClause" (PVar "patterns") PWild) (EFieldAccess (EVar "clause") "source")) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "parameters") (EVar "state")) (EVar "output")) (EVar "failed")) (EVar "patterns")) (EFieldAccess (EVar "clause") "parameters"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitBody") (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EApp (EVar "Some") (EVar "failed")))))) (EFieldAccess (EVar "clause") "body"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 35))) (EListLit))))))))))
(DTypeSig false "targetsLabel" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyCon "Bool"))))
(DFunDef false "targetsLabel" ((PVar "target")) (EApp (EDictApp "any") (ELam ((PVar "item")) (EMatch (EVar "item") (arm (PCon "Emit" PWild (PVar "operands")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "LabelTarget") (EVar "target"))))) (EVar "operands"))) (arm (PCon "Label" PWild) () (EVar "False"))))))
(DTypeSig false "emitClauses" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "FramedClause")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitClauses" ((PVar "emitBody") (PVar "state") (PVar "output")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 27))) (EListLit (EApp (EApp (EVar "sourceSite") (EVar "state")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "site")))))) (clause ((PList (PVar "clause"))) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitClause") (EVar "emitBody")) (EVar "state")) (EVar "output")) (EVar "failed")) (EVar "clause"))) (ELam (PWild) (ELet false (PCon "CClause" (PVar "patterns") PWild) (EFieldAccess (EVar "clause") "source") (ELet false PWild (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "patternCanFail")) (EVar "patterns")) (EApp (EApp (EVar "targetsLabel") (EVar "failed")) (EUnOp "!" (EFieldAccess (EVar "output") "code")))) (EBlock (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "failed")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 27))) (EListLit (EApp (EApp (EVar "sourceSite") (EVar "state")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "site")))))) (ELit LUnit)) (EApp (EVar "Ok") (ELit LUnit)))))))) (clause ((PCons (PVar "clause") (PVar "rest"))) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitClause") (EVar "emitBody")) (EVar "state")) (EVar "output")) (EVar "failed")) (EVar "clause"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "failed"))) (EApp (EVar "go") (EVar "rest"))))))))) (EVar "go")))
(DTypeSig false "emitListUnit" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "SelfRef") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitListUnit" ((PVar "state") (PVar "output") (PVar "self")) (ELet false (PVar "builder") (EApp (EVar "freshSlot") (EVar "output")) (ELet false (PVar "loop") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 105))) (EListLit)) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "builder"))) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "loop"))) (EApp (EApp (EApp (EApp (EVar "emitClauses") (ELam ((PVar "out") (PVar "node")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitListTail") (EApp (EVar "emitExpr") (EVar "state"))) (EVar "state")) (ERecordUpdate (EVar "out") ((fa "allowTailCalls" (EVar "False"))))) (EVar "self")) (EVar "builder")) (EVar "loop")) (EVar "node")))) (EVar "state")) (EVar "output")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "clauses"))))))))
(DTypeSig false "functionCodeOrder" (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyApp (TyCon "List") (TyCon "AsmItem"))))
(DFunDef false "functionCodeOrder" ((PVar "items")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild (PVar "code")) (EVar "code")) (clause ((PCons (PAs "item" (PCon "Label" (PVar "label"))) (PVar "rest")) (PVar "returning") (PVar "targets") (PVar "code")) (EBlock (DoLet false false (PVar "next") (EIf (EVar "returning") (EApp (EApp (EVar "Labels.insert") (EVar "label")) (EVar "targets")) (EVar "targets"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "returning")) (EVar "next")) (EBinOp "::" (EVar "item") (EVar "code")))))) (clause ((PCons (PAs "item" (PCon "Emit" (PLit (LInt 19)) (PList (PCon "LabelTarget" (PVar "target"))))) (PVar "rest")) PWild (PVar "targets") (PVar "code")) (EIf (EApp (EApp (EVar "Labels.has") (EVar "target")) (EVar "targets")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "True")) (EVar "targets")) (EBinOp "::" (EApp (EApp (EVar "Emit") (ELit (LInt 35))) (EListLit)) (EVar "code"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "False")) (EVar "targets")) (EBinOp "::" (EVar "item") (EVar "code"))))) (clause ((PCons (PAs "item" (PCon "Emit" (PLit (LInt 35)) (PList))) (PVar "rest")) PWild (PVar "targets") (PVar "code")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "True")) (EVar "targets")) (EBinOp "::" (EVar "item") (EVar "code")))) (clause ((PCons (PVar "item") (PVar "rest")) PWild (PVar "targets") (PVar "code")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "False")) (EVar "targets")) (EBinOp "::" (EVar "item") (EVar "code")))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "items")) (EVar "False")) (EMethodRef "empty")) (EListLit))))
(DTypeSig false "emitUnit" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "SelfRef")) (TyFun (TyCon "FunctionUnit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitUnit" ((PVar "state") (PVar "candidates") (PVar "unit")) (EBlock (DoLet false false (PVar "output") (EApp (EVar "newFunction") (EVar "unit"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "unit") "name")) (EVar "candidates")) (arm (PCon "Some" (PVar "self")) ((GBool (EApp (EApp (EVar "supportsListFrame") (EVar "self")) (EFieldAccess (EVar "unit") "frame")))) (EApp (EApp (EApp (EVar "emitListUnit") (EVar "state")) (EVar "output")) (EVar "self"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitClauses") (EApp (EVar "emitExpr") (EVar "state"))) (EVar "state")) (EVar "output")) (EFieldAccess (EFieldAccess (EVar "unit") "frame") "clauses"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EApp (EVar "functionCodeOrder") (EUnOp "!" (EFieldAccess (EVar "output") "code")))) (EListLit)) (arm (PCon "Err" (PVar "fault")) () (EApp (EApp (EVar "failure") (EVar "output")) (EApp (EMethodRef "display") (EVar "fault")))) (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))))) (ELam ((PVar "assembled")) (ELet false (PVar "code") (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EFieldAccess (EVar "unit") "name")) (EFieldAccess (EFieldAccess (EVar "unit") "frame") "argumentCount")) (EUnOp "!" (EFieldAccess (EVar "output") "nextSlot"))) (EApp (EMethodRef "length") (EFieldAccess (EFieldAccess (EVar "unit") "frame") "captures"))) (EFieldAccess (EVar "assembled") "code")) (EApp (EVar "Ok") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "unit") "index")) (EVar "code")) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))))))))))))
(DTypeSig false "reserveTop" (TyFun (TyCon "Bool") (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "reserveTop" ((PVar "whole") (PVar "state") (PVar "moduleName") (PVar "facts")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") (PVar "binder")) (PVar "rest"))) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "whole")) (EBinOp "/=" (EVar "owner") (ELit (LString "")))) (EBinOp "/=" (EVar "owner") (EVar "moduleName"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "cross-module emission is not supported yet")))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate function name")))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "layoutFunction") (EVar "loc")) (EVar "clauses")) (arm (PCon "Err" (PVar "faults")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EMethodRef "display") (EVar "faults"))))) (arm (PCon "Ok" (PVar "frame")) () (EApp (EVar "Ok") (EVar "frame"))))) (ELam ((PVar "frame")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveFrame") (EVar "state")) (EVar "name")) (EVar "frame"))) (ELam ((PVar "index")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ETuple (EMethodRef "index") (EFieldAccess (EVar "frame") "argumentCount"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globalBinders")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "binder")) (EUnOp "!" (EFieldAccess (EVar "state") "globalBinders")))) (EApp (EVar "go") (EVar "rest"))))))))))))))) (EVar "go")))
(DTypeSig false "emitUnits" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "SelfRef")) (TyFun (TyApp (TyCon "List") (TyCon "FunctionUnit")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitUnits" ((PVar "state") (PVar "candidates")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "unit") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PCon "EmitFault" (PVar "origin") (PVar "message"))) (EApp (EApp (EVar "EmitFault") (EFieldAccess (EAnnot (EVar "unit") (TyCon "FunctionUnit")) "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))))) (EApp (EApp (EApp (EVar "emitUnit") (EVar "state")) (EVar "candidates")) (EVar "unit")))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig true "emitObject" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject")))))))
(DFunDef false "emitObject" ((PVar "requirement") (PVar "moduleName")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitObjectWith") (EVar "False")) (EVar "PackedStarts")) (EApp (EApp (EVar "byName") (EVar "moduleName")) (EListLit))) (EListLit)) (EVar "requirement")) (EVar "moduleName")))
(DTypeSig true "emitProgramObject" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject")))))))
(DFunDef false "emitProgramObject" ((PVar "requirement") (PVar "moduleName")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitObjectWith") (EVar "True")) (EVar "PackedStarts")) (EApp (EApp (EVar "byName") (EVar "moduleName")) (EListLit))) (EListLit)) (EVar "requirement")) (EVar "moduleName")))
(DData Public "NativeSiteEncoding" () ((variant "PackedStarts" (ConPos)) (variant "ObjectRanges" (ConPos))) ())
(DTypeSig true "emitProgramObjectWithNatives" (TyFun (TyCon "NativeSiteEncoding") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject"))))))))))
(DFunDef false "emitProgramObjectWithNatives" ((PVar "sites") (PVar "nativeNames") (PVar "importedKeys") (PVar "requirement") (PVar "moduleName")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitObjectWith") (EVar "True")) (EVar "sites")) (EApp (EApp (EVar "byName") (EVar "moduleName")) (EVar "nativeNames"))) (EVar "importedKeys")) (EVar "requirement")) (EVar "moduleName")))
(DTypeSig true "emitProgramObjectLinked" (TyFun (TyCon "NativeSiteEncoding") (TyFun (TyApp (TyCon "List") (TyCon "NativeSelection")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject")))))))))
(DFunDef false "emitProgramObjectLinked" ((PVar "sites") (PVar "natives") (PVar "requirement") (PVar "moduleName") (PAs "cp" (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitObjectWith") (EVar "True")) (EVar "sites")) (ELam (PWild (PVar "binds")) (EApp (EVar "Ok") (ETuple (EVar "binds") (EVar "natives"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "LinkedInstance")) (EFieldAccess (EVar "i") "liKey")))) (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedInstances"))) (EVar "requirement")) (EVar "moduleName")) (EVar "cp")))
(DTypeSig false "byName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))))))
(DFunDef false "byName" ((PVar "moduleName") (PVar "names") (PVar "facts") (PVar "binds")) (EApp (EApp (EApp (EApp (EVar "partitionNativeBindings") (EVar "moduleName")) (EVar "facts")) (EVar "binds")) (EVar "names")))
(DTypeSig false "emitObjectWith" (TyFun (TyCon "Bool") (TyFun (TyCon "NativeSiteEncoding") (TyFun (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyCon "CProgram") (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "BytecodeObject")))))))))))
(DFunDef false "emitObjectWith" ((PVar "whole") (PVar "sites") (PVar "selectNatives") (PVar "importedKeys") (PVar "requirement") (PVar "moduleName") (PAs "cp" (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild (PVar "facts"))) (PVar "plan")) (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EApp (EApp (EApp (EVar "validateForEmission") (EVar "VmBackend")) (EFieldAccess (EFieldAccess (EVar "plan") "externRequirements") "runtimeDomain")) (EVar "requirement")) (EVar "plan")) (EVar "cp"))) (DoExpr (EMatch (EFieldAccess (EVar "checked") "defects") (arm (PCons (PVar "defect") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (EApp (EVar "coreDefectMessage") (EVar "defect"))))) (arm (PList) () (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "checked") "externFindings"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (EApp (EVar "renderExternRefusal") (EFieldAccess (EVar "checked") "externFindings")))) (EBlock (DoLet false false (PVar "state") (EApp (EVar "newState") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "binderTypes")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PVar "row")) (EApp (EApp (EVar "addBinderRow") (EVar "row")) (EVar "table")))) (EMethodRef "empty")) (EFieldAccess (EVar "facts") "factBinders")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectNatives") (EVar "facts")) (EVar "binds"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "localBinds") (PVar "natives")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "reserveTop") (EVar "whole")) (EVar "state")) (EVar "moduleName")) (EVar "facts")) (EVar "localBinds"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "reserveImplFrames") (EVar "state")) (EApp (EApp (EVar "omFromNames") (EVar "importedKeys")) (EVar "omEmpty"))) (EVar "impls")) (EVar "plan"))) (ELam ((PVar "implFrames")) (ELet false PWild (EApp (EApp (EMethodRef "map") (ELam ((PVar "unit")) (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "BytecodeFunction") (EFieldAccess (EVar "unit") "index"))))) (EApp (EVar "orderedUnits") (EVar "state"))) (ELet false PWild (EApp (EApp (EDictApp "each") (EApp (EVar "reserveNativeReference") (EVar "state"))) (EVar "natives")) (ELet false PWild (EApp (EApp (EVar "reserveGlobalValues") (EVar "state")) (EVar "facts")) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Ok" (PVar "identity")) () (EApp (EVar "Ok") (EVar "identity"))) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (ELit (LString "invalid planned type identities"))))))) (ELam ((PVar "identity")) (ELet false (PVar "encode") (EMatch (EVar "sites") (arm (PCon "PackedStarts") () (EApp (EVar "packSite") (EVar "identity"))) (arm (PCon "ObjectRanges") () (ELam ((PVar "loc")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "sourceSite") (EVar "state")) (EVar "loc"))) (DoExpr (EIf (EBinOp "==" (EMethodRef "index") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "+" (EApp (EApp (EVar "shiftLeft") (ELit (LInt 2))) (EBinOp "+" (EVar "siteFileShift") (EVar "siteFileBits"))) (EMethodRef "index")))))))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nativeSites")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PVar "native")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EAnnot (EVar "native") (TyCon "NativeSelection")) "name")) (EVar "encode")) (EVar "table")))) (EMethodRef "empty")) (EVar "natives"))) (ELet false (PVar "constructors") (EIf (EVar "whole") (EVar "reserveProgramConstructors") (EVar "reserveConstructors")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "constructors") (EVar "state")) (EVar "moduleName")) (EVar "facts")) (EFieldAccess (EVar "plan") "constructorFacts")) (EFieldAccess (EVar "identity") "types"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reserveRuntimeExterns") (EVar "state")) (EFieldAccess (EVar "plan") "externRequirements"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "reserveDictionaryTables") (EVar "state")) (EApp (EApp (EVar "omFromNames") (EVar "importedKeys")) (EVar "omEmpty"))) (EVar "facts")) (EVar "plan")) (EVar "implFrames"))) (ELam (PWild) (ELet false (PVar "units") (EApp (EVar "orderedUnits") (EVar "state")) (ELet false (PVar "candidates") (EApp (EApp (EApp (EVar "listLoopCandidates") (EFieldAccess (EVar "plan") "trmc")) (EVar "units")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "frame")) (EVar "frame"))) (EApp (EMethodRef "toList") (EVar "implFrames")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitUnits") (EVar "state")) (EVar "candidates")) (EVar "units"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EIf (EVar "whole") (EVar "emitProgramInitializer") (EVar "emitInitializer")) (EVar "state")) (EVar "moduleName")) (EFieldAccess (EVar "plan") "globalInit"))) (ELam ((PVar "initializer")) (ELet false (PVar "object") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "BytecodeObject") (EVar "isaVersion")) (EVar "abiVersion")) (EVar "moduleName")) (EVar "None")) (EListLit)) (EListLit)) (EApp (EVar "orderedConstants") (EVar "state"))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "references")))) (EApp (EVar "M.values") (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "sites")))) (EVar "initializer")) (EMatch (EApp (EVar "validateObject") (EVar "object")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "moduleName")) (EApp (EMethodRef "display") (EVar "fault"))))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (EVar "object")))))))))))))))))))))))))))))))))))))))))
