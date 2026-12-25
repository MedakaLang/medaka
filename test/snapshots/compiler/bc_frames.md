# META
source_lines=567
stages=DESUGAR,MARK
# SOURCE
import ir.core_ir.{
  CExpr(..), CClause(..), CBind(..), CField(..), CArm(..), CGuard(..),
  CStmt(..), givenNames
}
import ir.core_walk.{patBinderIds}
import frontend.ast.{Pat(..), BinderId(..), Loc(..), noDeclLoc}
import map as M
import list.{mapWithIndex, reverse}

-- Addresses on optimized Core are not lexical answers. This VM-owned value
-- resolves the final tree without changing it; emission consumes these facts.
public export data FrameAccess =
  | LocalSlot Int
  | CaptureSlot Int
  | GlobalName String
  deriving (Eq, Debug)
public export data FrameRead = FrameRead {
  name : String,
  access : FrameAccess,
  cell : Bool,
  binder : Option (String, Int),
} deriving (Eq, Debug)
public export data SlotBinding = SlotBinding {
  name : String,
  owner : Int,
  slot : Int,
  cell : Bool,
  binder : Option (String, Int),
} deriving (Eq, Debug)
public export data Capture = Capture {
  name : String,
  source : FrameAccess,
  cell : Bool,
} deriving (Eq, Debug)

public export data ChildRole =
  | AppHead
  | AppArgument Int
  | LetRhs
  | LetBody
  | Scrutinee
  | ArmGuard Int Int
  | ArmBody Int
  | Condition
  | ThenBranch
  | ElseBranch
  | LeftOperand
  | RightOperand
  | UnaryOperand
  | Element Int
  | FieldValue Int
  | Receiver
  | RangeStart
  | RangeEnd
  | StatementValue Int
  | GroupInitializer Int
  deriving (Eq, Debug)
public export data BindingSite =
  | PatternSite
  | GroupSite Int
  | GuardSite Int Int
  | ArmPattern Int
  | StatementSite Int
  deriving (Eq, Debug)

public export data FramedNode = FramedNode {
  source : CExpr,
  reads : List FrameRead,
  bindings : List (BindingSite, List SlotBinding),
  children : List (ChildRole, FramedNode),
  functions : List (Int, FunctionFrame),
}
public export data FramedClause = FramedClause {
  source : CClause,
  parameters : List (List SlotBinding),
  body : FramedNode,
}
public export data FunctionFrame = FunctionFrame {
  identity : Int,
  argumentCount : Int,
  slotCount : Int,
  captures : List Capture,
  clauses : List FramedClause,
  site : Loc,
}
public export data FrameDefect =
  | EmptyFunction Int
  | ClauseArity Int Int Int
  | InvalidArmOwner Int Int
  | AlternativeBindings Int Int
  | AlternativeGuardCount Int Int Int
  | MissingCaptureOwner String
  deriving (Eq, Debug, Display)

type Scope = M.Map String SlotBinding
data Planning = Planning {
  nextFunction : Ref Int,
  defects : Ref (List FrameDefect),
}
data FrameState = FrameState {
  identity : Int,
  nextSlot : Ref Int,
  parent : Option FrameState,
  captures : Ref (List Capture),
  captureIndex : Ref (M.Map (Int, Int) Int),
  captureCount : Ref Int,
  planning : Planning,
}
data ArmSlots = ArmSlots { pattern : Scope, guards : M.Map Int Scope }

defect : FrameState -> FrameDefect -> Unit
defect state fault = state.planning.defects := fault :: !state.planning.defects

freshState : Planning -> Option FrameState -> Int -> FrameState
freshState planning parent arity =
  let identity = !planning.nextFunction
  planning.nextFunction := identity + 1
  FrameState {
    identity = identity,
    nextSlot = Ref arity,
    parent = parent,
    captures = Ref [],
    captureIndex = Ref empty,
    captureCount = Ref 0,
    planning = planning,
  }

-- Captures retain recursive cells themselves. A variable read dereferences a
-- cell, but constructing a closure copies its raw local/capture word.
resolveBinding : FrameState -> SlotBinding -> FrameRead
resolveBinding state binding =
  let access =
    if binding.owner == state.identity then
      LocalSlot binding.slot
    else match M.get (binding.owner, binding.slot) !state.captureIndex
      Some index => CaptureSlot index
      None => match state.parent
        None =>
          defect state (MissingCaptureOwner binding.name)
          GlobalName binding.name
        Some parent =>
          let source = resolveBinding parent binding
          let index = !state.captureCount
          state.captureCount := index + 1
          state.captureIndex :=
            M.insert (binding.owner, binding.slot) index !state.captureIndex
          state.captures :=
            Capture {
                name = binding.name,
                source = source.access,
                cell = binding.cell,
              }
              :: !state.captures
          CaptureSlot index
  FrameRead {
    name = binding.name,
    access = access,
    cell = binding.cell,
    binder = binding.binder,
  }

resolveRead : FrameState -> Scope -> String -> FrameRead
resolveRead state scope name = match M.get name scope
  Some binding => resolveBinding state binding
  None => FrameRead {
    name = name,
    access = GlobalName name,
    cell = False,
    binder = None,
  }

allocate : FrameState -> Bool -> (String, Option (String, Int)) -> SlotBinding
allocate state cell (name, binder) =
  let slot = !state.nextSlot
  state.nextSlot := slot + 1
  slotBinding state cell slot name binder

slotBinding : FrameState ->
  Bool ->
  Int ->
  String ->
  Option (String, Int) ->
  SlotBinding
slotBinding state cell slot name binder = SlotBinding {
  name = name,
  owner = state.identity,
  slot = slot,
  cell = cell,
  binder = binder,
}

binderId : BinderId -> Option (String, Int)
binderId (BinderId moduleName ordinal) =
  if ordinal < 0 then None else Some (moduleName, ordinal)

patternNames : Pat -> List (String, Option (String, Int))
patternNames pat = map ((name, id) => (name, binderId id)) (patBinderIds pat)

extend : Scope -> List SlotBinding -> Scope
extend =
  fold (scope binding => M.insert (binding : SlotBinding).name binding scope)

bindNames : FrameState ->
  Scope ->
  Bool ->
  List (String, Option (String, Int)) ->
  (Scope, List SlotBinding)
bindNames state scope cell names =
  let bindings = map (allocate state cell) names
  (extend scope bindings, bindings)

node : CExpr ->
  List FrameRead ->
  List (BindingSite, List SlotBinding) ->
  List (ChildRole, FramedNode) ->
  List (Int, FunctionFrame) ->
  FramedNode
node source reads bindings children functions = FramedNode {
  source = source,
  reads = reads,
  bindings = bindings,
  children = children,
  functions = functions,
}

arityOf : List CClause -> Int
arityOf [] = 0
arityOf ((CClause pats _) :: _) = length pats

frame : Planning ->
  Option FrameState ->
  Scope ->
  Loc ->
  List CClause ->
  FunctionFrame
frame planning parent scope site clauses =
  let arity = arityOf clauses
  let state = freshState planning parent arity
  if isEmpty clauses then defect state (EmptyFunction state.identity)
  let framed = map (planClause state scope arity) clauses
  FunctionFrame {
    identity = state.identity,
    argumentCount = arity,
    slotCount = !state.nextSlot,
    captures = reverse !state.captures,
    clauses = framed,
    site = site,
  }

-- A frame with no slots, captures or clauses, placed nowhere: the base the
-- emitter's tests and the module initializer adjust or use as is.
export
emptyFrame : FunctionFrame
emptyFrame = FunctionFrame {
  identity = 0,
  argumentCount = 0,
  slotCount = 0,
  captures = [],
  clauses = [],
  site = noDeclLoc,
}

planClause : FrameState -> Scope -> Int -> CClause -> FramedClause
planClause state scope arity (clause@(CClause pats body)) =
  if length pats /= arity then
    defect state (ClauseArity state.identity arity (length pats))
  let parameters = mapWithIndex (parameterBindings state) pats
  let inner = fold extend scope parameters
  let body2 = planNode state inner body
  FramedClause { source = clause, parameters = parameters, body = body2 }

-- Clause selection leaves the incoming words intact. A closure captures a
-- parameter's value before a tail call can reuse its frame.
parameterBindings : FrameState -> Int -> Pat -> List SlotBinding
parameterBindings state slot = go
  where
    go (PVar name _ id) = [slotBinding state False slot name (binderId id)]
    go (PAnn pat _ | PLoc _ pat) = go pat
    go pat = map (allocate state False) (patternNames pat)

export
layoutFunction : Loc -> List CClause -> Result (List FrameDefect) FunctionFrame
layoutFunction site clauses =
  let planning = Planning { nextFunction = Ref 0, defects = Ref [] }
  let result = frame planning None empty site clauses
  if isEmpty !planning.defects then
    Ok result
  else
    Err (reverse !planning.defects)

planMany : FrameState ->
  Scope ->
  (Int -> ChildRole) ->
  List CExpr ->
  List (ChildRole, FramedNode)
planMany state scope role expressions = go 0 expressions
  where
    go _ [] = []
    go i (e :: rest) =
      let child = planNode state scope e
      (role i, child) :: go (i + 1) rest

planFields : FrameState -> Scope -> List CField -> List (ChildRole, FramedNode)
planFields state scope fields = go 0 fields
  where
    go _ [] = []
    go i ((CField _ _ value) :: rest) =
      let child = planNode state scope value
      (FieldValue i, child) :: go (i + 1) rest

planNode : FrameState -> Scope -> CExpr -> FramedNode
planNode _ _ (source@(CLit _)) = node source [] [] [] []
planNode state scope (CStatic inner) = planNode state scope inner
planNode state scope (source@(CVar name _)) =
  node source [resolveRead state scope name] [] [] []
planNode state scope (source@(CDict name routes)) =
  node
    source
    (map (resolveRead state scope) (name :: flatMap givenNames routes))
    []
    []
    []
planNode state scope (source@(CMethod _ evidence)) =
  let names =
    flatMap
      givenNames
      (evidence.meDispatch :: evidence.mePrereqs ++ evidence.meContext)
  node source (map (resolveRead state scope) names) [] [] []
planNode state scope (source@(CApp head arguments _)) =
  let hd = planNode state scope head
  node
    source
    []
    []
    ((AppHead, hd) :: planMany state scope AppArgument arguments)
    []
planNode state scope (source@(CLam pats body)) =
  let child =
    frame state.planning (Some state) scope noDeclLoc [CClause pats body]
  node source [] [] [] [(0, child)]
planNode state scope (source@(CLet recursive pat rhs body)) =
  let (inner, bindings) = bindNames state scope recursive (patternNames pat)
  let rhs2 = planNode state (if recursive then inner else scope) rhs
  let body2 = planNode state inner body
  node source [] [(PatternSite, bindings)] [(LetRhs, rhs2), (LetBody, body2)] []
planNode state scope (source@(CLetGroup binds body)) =
  planGroup state scope source binds body
planNode state scope (source@(CMatch scrut arms)) =
  planMatch state scope source scrut arms
planNode state scope (source@(CDecision scrut arms _)) =
  planMatch state scope source scrut arms
planNode state scope (source@(CIf condition yes no)) =
  let c = planNode state scope condition
  let y = planNode state scope yes
  let n = planNode state scope no
  node source [] [] [(Condition, c), (ThenBranch, y), (ElseBranch, n)] []
planNode state scope (source@(CBinPrim _ left right _ _)) =
  let l = planNode state scope left
  let r = planNode state scope right
  node source [] [] [(LeftOperand, l), (RightOperand, r)] []
planNode state scope (source@(CUnOp _ value _ _)) =
  node source [] [] [(UnaryOperand, planNode state scope value)] []
planNode state scope (source@(CTuple values)) =
  node source [] [] (planMany state scope Element values) []
planNode state scope (source@(CList values)) =
  node source [] [] (planMany state scope Element values) []
planNode state scope (source@(CArray values)) =
  node source [] [] (planMany state scope Element values) []
planNode state scope (source@(CRecord _ fields)) =
  node source [] [] (planFields state scope fields) []
planNode state scope (source@(CFieldAccess value _ _ _)) =
  node source [] [] [(Receiver, planNode state scope value)] []
planNode state scope (source@(CRecordUpdate _ base fields)) =
  planUpdate state scope source base fields
planNode state scope (source@(CVariantUpdate _ base fields)) =
  planUpdate state scope source base fields
planNode state scope (source@(CRangeList lo hi _)) =
  planRange state scope source lo hi
planNode state scope (source@(CRangeArray lo hi _)) =
  planRange state scope source lo hi
planNode state scope (source@(CBlock statements)) =
  let (bindings, children) = planStatements state scope 0 statements
  node source [] bindings children []

planUpdate : FrameState -> Scope -> CExpr -> CExpr -> List CField -> FramedNode
planUpdate state scope source base fields =
  let receiver = planNode state scope base
  node source [] [] ((Receiver, receiver) :: planFields state scope fields) []

planRange : FrameState -> Scope -> CExpr -> CExpr -> CExpr -> FramedNode
planRange state scope source lo hi =
  let start = planNode state scope lo
  let end = planNode state scope hi
  node source [] [] [(RangeStart, start), (RangeEnd, end)] []

planStatements : FrameState ->
  Scope ->
  Int ->
  List CStmt ->
  (List (BindingSite, List SlotBinding), List (ChildRole, FramedNode))
planStatements _ _ _ [] = ([], [])
planStatements state scope i (statement :: rest) =
  let (expression, inner, bindings, rhsScope) = match statement
    CSExpr e => (e, scope, [], scope)
    CSLet recursive pat e =>
      let (next, bindings) = bindNames state scope recursive (patternNames pat)
      (e, next, bindings, if recursive then next else scope)
    CSAssign name e =>
      let (next, bindings) = bindNames state scope False [(name, None)]
      (e, next, bindings, scope)
  let value = planNode state rhsScope expression
  let (moreBindings, children) = planStatements state inner (i + 1) rest
  (
    (StatementSite i, bindings) :: moreBindings,
    (StatementValue i, value) :: children,
  )

planGroup : FrameState -> Scope -> CExpr -> List CBind -> CExpr -> FramedNode
planGroup state scope source binds body =
  let names = map ((CBind name _ _ id) => (name, binderId id)) binds
  let (inner, bindings) = bindNames state scope True names
  let (children, functions) = planMembers state inner 0 binds
  let body2 = planNode state inner body
  node
    source
    []
    (groupBindings 0 bindings)
    (children ++ [(LetBody, body2)])
    functions

groupBindings : Int -> List SlotBinding -> List (BindingSite, List SlotBinding)
groupBindings _ [] = []
groupBindings i (binding :: rest) =
  (GroupSite i, [binding]) :: groupBindings (i + 1) rest

planMembers : FrameState ->
  Scope ->
  Int ->
  List CBind ->
  (List (ChildRole, FramedNode), List (Int, FunctionFrame))
planMembers state scope start binds = go start binds
  where
    go _ [] = ([], [])
    go i ((CBind _ clauses loc _) :: rest) =
      let (values, functions) = match clauses
        [CClause [] body] =>
          ([(GroupInitializer i, planNode state scope body)], [])
        _ =>
          let f = frame state.planning (Some state) scope loc clauses
          ([], [(i, f)])
      let (moreValues, moreFunctions) = go (i + 1) rest
      (values ++ moreValues, functions ++ moreFunctions)

reuseBindings : FrameState ->
  Int ->
  Int ->
  Scope ->
  List (String, Option (String, Int)) ->
  List SlotBinding
reuseBindings state arm phase existing names =
  let wanted = M.fromList (map ((name, _) => (name, ())) names)
  if M.keys wanted /= M.keys existing then
    defect state (AlternativeBindings arm phase)
  filterMap ((name, _) => M.get name existing) names

armBindings : FrameState ->
  Scope ->
  Int ->
  Int ->
  Option Scope ->
  List (String, Option (String, Int)) ->
  (Scope, List SlotBinding)
armBindings state scope _ _ None names = bindNames state scope False names
armBindings state scope arm phase (Some existing) names =
  let bindings = reuseBindings state arm phase existing names
  (extend scope bindings, bindings)

bindingMap : List SlotBinding -> Scope
bindingMap bindings =
  M.fromList (map (binding => ((binding : SlotBinding).name, binding)) bindings)

planGuards : FrameState ->
  Scope ->
  Int ->
  Int ->
  Option ArmSlots ->
  List CGuard ->
  (Scope, List (BindingSite, List SlotBinding), List (ChildRole, FramedNode), M.Map Int Scope)
planGuards state scope arm start reuse guards = go scope start guards
  where
    go scope _ [] = (scope, [], [], empty)
    go scope i (guard :: rest) =
      let (expression, names) = match guard
        CGBool e => (e, [])
        CGBind pat e => (e, patternNames pat)
      let value = planNode state scope expression
      let existing =
        map
          (slots => match M.get i slots.guards
            Some found => found
            None => empty)
          reuse
      let (inner, bindings) = armBindings state scope arm i existing names
      let (out, moreBindings, children, maps) = go inner (i + 1) rest
      (
        out,
        (GuardSite arm i, bindings) :: moreBindings,
        (ArmGuard arm i, value) :: children,
        M.insert i (bindingMap bindings) maps,
      )

planMatch : FrameState -> Scope -> CExpr -> CExpr -> List CArm -> FramedNode
planMatch state scope source scrut arms =
  let value = planNode state scope scrut
  let (bindings, children) = planArms state scope empty 0 arms
  node source [] bindings ((Scrutinee, value) :: children) []

planArms : FrameState ->
  Scope ->
  M.Map Int ArmSlots ->
  Int ->
  List CArm ->
  (List (BindingSite, List SlotBinding), List (ChildRole, FramedNode))
planArms state scope owners start arms = go owners start arms
  where
    go _ _ [] = ([], [])
    go owners i (arm :: rest) =
      let (pat, guards, body, reuse) = match arm
        CArm pat guards body => (pat, guards, Some body, None)
        CArmAlt pat guards owner =>
          let found = M.get owner owners
          match found
            None => defect state (InvalidArmOwner i owner)
            Some slots =>
              if length guards /= M.size slots.guards then
                defect
                  state
                  (AlternativeGuardCount
                    i
                    (M.size slots.guards)
                    (length guards))
          (pat, guards, None, found)
      let (inner, bindings) =
        armBindings
          state
          scope
          i
          (-1)
          (map (slots => slots.pattern) reuse)
          (patternNames pat)
      let (bodyScope, guardBindings, guardChildren, guardMaps) =
        planGuards state inner i 0 reuse guards
      let bodyChild = match body
        None => []
        Some expression => [(ArmBody i, planNode state bodyScope expression)]
      let owners2 = match body
        None => owners
        Some _ =>
          M.insert
            i
            ArmSlots { pattern = bindingMap bindings, guards = guardMaps }
            owners
      let (moreBindings, children) = go owners2 (i + 1) rest
      (
        (ArmPattern i, bindings) :: guardBindings ++ moreBindings,
        guardChildren ++ bodyChild ++ children,
      )
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CClause" true) (mem "CBind" true) (mem "CField" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "givenNames" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinderIds" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "BinderId" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "reverse" false))))
(DData Public "FrameAccess" () ((variant "LocalSlot" (ConPos (TyCon "Int"))) (variant "CaptureSlot" (ConPos (TyCon "Int"))) (variant "GlobalName" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "FrameAccess")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LocalSlot" (PVar "$der$a0")) (PCon "LocalSlot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CaptureSlot" (PVar "$der$a0")) (PCon "CaptureSlot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GlobalName" (PVar "$der$a0")) (PCon "GlobalName" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FrameAccess")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LocalSlot" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LocalSlot ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CaptureSlot" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CaptureSlot ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GlobalName" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "GlobalName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "FrameRead" () ((variant "FrameRead" (ConNamed (field "name" (TyCon "String")) (field "access" (TyCon "FrameAccess")) (field "cell" (TyCon "Bool")) (field "binder" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "FrameRead")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FrameRead" ((rf "name" (PVar "$der$a0")) (rf "access" (PVar "$der$a1")) (rf "cell" (PVar "$der$a2")) (rf "binder" (PVar "$der$a3"))) false) (PRec "FrameRead" ((rf "name" (PVar "$der$b0")) (rf "access" (PVar "$der$b1")) (rf "cell" (PVar "$der$b2")) (rf "binder" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "FrameRead")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FrameRead" ((rf "name" (PVar "$der$a0")) (rf "access" (PVar "$der$a1")) (rf "cell" (PVar "$der$a2")) (rf "binder" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FrameRead {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", access = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", cell = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", binder = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Public "SlotBinding" () ((variant "SlotBinding" (ConNamed (field "name" (TyCon "String")) (field "owner" (TyCon "Int")) (field "slot" (TyCon "Int")) (field "cell" (TyCon "Bool")) (field "binder" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "SlotBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SlotBinding" ((rf "name" (PVar "$der$a0")) (rf "owner" (PVar "$der$a1")) (rf "slot" (PVar "$der$a2")) (rf "cell" (PVar "$der$a3")) (rf "binder" (PVar "$der$a4"))) false) (PRec "SlotBinding" ((rf "name" (PVar "$der$b0")) (rf "owner" (PVar "$der$b1")) (rf "slot" (PVar "$der$b2")) (rf "cell" (PVar "$der$b3")) (rf "binder" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "SlotBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SlotBinding" ((rf "name" (PVar "$der$a0")) (rf "owner" (PVar "$der$a1")) (rf "slot" (PVar "$der$a2")) (rf "cell" (PVar "$der$a3")) (rf "binder" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SlotBinding {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", owner = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", slot = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", cell = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", binder = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "Capture" () ((variant "Capture" (ConNamed (field "name" (TyCon "String")) (field "source" (TyCon "FrameAccess")) (field "cell" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "Capture")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Capture" ((rf "name" (PVar "$der$a0")) (rf "source" (PVar "$der$a1")) (rf "cell" (PVar "$der$a2"))) false) (PRec "Capture" ((rf "name" (PVar "$der$b0")) (rf "source" (PVar "$der$b1")) (rf "cell" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Capture")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Capture" ((rf "name" (PVar "$der$a0")) (rf "source" (PVar "$der$a1")) (rf "cell" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Capture {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", source = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", cell = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "ChildRole" () ((variant "AppHead" (ConPos)) (variant "AppArgument" (ConPos (TyCon "Int"))) (variant "LetRhs" (ConPos)) (variant "LetBody" (ConPos)) (variant "Scrutinee" (ConPos)) (variant "ArmGuard" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "ArmBody" (ConPos (TyCon "Int"))) (variant "Condition" (ConPos)) (variant "ThenBranch" (ConPos)) (variant "ElseBranch" (ConPos)) (variant "LeftOperand" (ConPos)) (variant "RightOperand" (ConPos)) (variant "UnaryOperand" (ConPos)) (variant "Element" (ConPos (TyCon "Int"))) (variant "FieldValue" (ConPos (TyCon "Int"))) (variant "Receiver" (ConPos)) (variant "RangeStart" (ConPos)) (variant "RangeEnd" (ConPos)) (variant "StatementValue" (ConPos (TyCon "Int"))) (variant "GroupInitializer" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "ChildRole")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AppHead") (PCon "AppHead")) () (EVar "True")) (arm (PTuple (PCon "AppArgument" (PVar "$der$a0")) (PCon "AppArgument" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LetRhs") (PCon "LetRhs")) () (EVar "True")) (arm (PTuple (PCon "LetBody") (PCon "LetBody")) () (EVar "True")) (arm (PTuple (PCon "Scrutinee") (PCon "Scrutinee")) () (EVar "True")) (arm (PTuple (PCon "ArmGuard" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ArmGuard" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ArmBody" (PVar "$der$a0")) (PCon "ArmBody" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Condition") (PCon "Condition")) () (EVar "True")) (arm (PTuple (PCon "ThenBranch") (PCon "ThenBranch")) () (EVar "True")) (arm (PTuple (PCon "ElseBranch") (PCon "ElseBranch")) () (EVar "True")) (arm (PTuple (PCon "LeftOperand") (PCon "LeftOperand")) () (EVar "True")) (arm (PTuple (PCon "RightOperand") (PCon "RightOperand")) () (EVar "True")) (arm (PTuple (PCon "UnaryOperand") (PCon "UnaryOperand")) () (EVar "True")) (arm (PTuple (PCon "Element" (PVar "$der$a0")) (PCon "Element" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "FieldValue" (PVar "$der$a0")) (PCon "FieldValue" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Receiver") (PCon "Receiver")) () (EVar "True")) (arm (PTuple (PCon "RangeStart") (PCon "RangeStart")) () (EVar "True")) (arm (PTuple (PCon "RangeEnd") (PCon "RangeEnd")) () (EVar "True")) (arm (PTuple (PCon "StatementValue" (PVar "$der$a0")) (PCon "StatementValue" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GroupInitializer" (PVar "$der$a0")) (PCon "GroupInitializer" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ChildRole")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "AppHead") () (ELit (LString "AppHead"))) (arm (PCon "AppArgument" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AppArgument ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LetRhs") () (ELit (LString "LetRhs"))) (arm (PCon "LetBody") () (ELit (LString "LetBody"))) (arm (PCon "Scrutinee") () (ELit (LString "Scrutinee"))) (arm (PCon "ArmGuard" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ArmGuard ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ArmBody" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ArmBody ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Condition") () (ELit (LString "Condition"))) (arm (PCon "ThenBranch") () (ELit (LString "ThenBranch"))) (arm (PCon "ElseBranch") () (ELit (LString "ElseBranch"))) (arm (PCon "LeftOperand") () (ELit (LString "LeftOperand"))) (arm (PCon "RightOperand") () (ELit (LString "RightOperand"))) (arm (PCon "UnaryOperand") () (ELit (LString "UnaryOperand"))) (arm (PCon "Element" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Element ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "FieldValue" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "FieldValue ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Receiver") () (ELit (LString "Receiver"))) (arm (PCon "RangeStart") () (ELit (LString "RangeStart"))) (arm (PCon "RangeEnd") () (ELit (LString "RangeEnd"))) (arm (PCon "StatementValue" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "StatementValue ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GroupInitializer" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "GroupInitializer ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "BindingSite" () ((variant "PatternSite" (ConPos)) (variant "GroupSite" (ConPos (TyCon "Int"))) (variant "GuardSite" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "ArmPattern" (ConPos (TyCon "Int"))) (variant "StatementSite" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "BindingSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PatternSite") (PCon "PatternSite")) () (EVar "True")) (arm (PTuple (PCon "GroupSite" (PVar "$der$a0")) (PCon "GroupSite" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GuardSite" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GuardSite" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ArmPattern" (PVar "$der$a0")) (PCon "ArmPattern" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "StatementSite" (PVar "$der$a0")) (PCon "StatementSite" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "BindingSite")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PatternSite") () (ELit (LString "PatternSite"))) (arm (PCon "GroupSite" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "GroupSite ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GuardSite" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GuardSite ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ArmPattern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ArmPattern ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "StatementSite" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "StatementSite ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "FramedNode" () ((variant "FramedNode" (ConNamed (field "source" (TyCon "CExpr")) (field "reads" (TyApp (TyCon "List") (TyCon "FrameRead"))) (field "bindings" (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding"))))) (field "children" (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode")))) (field "functions" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FunctionFrame"))))))) ())
(DData Public "FramedClause" () ((variant "FramedClause" (ConNamed (field "source" (TyCon "CClause")) (field "parameters" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (field "body" (TyCon "FramedNode"))))) ())
(DData Public "FunctionFrame" () ((variant "FunctionFrame" (ConNamed (field "identity" (TyCon "Int")) (field "argumentCount" (TyCon "Int")) (field "slotCount" (TyCon "Int")) (field "captures" (TyApp (TyCon "List") (TyCon "Capture"))) (field "clauses" (TyApp (TyCon "List") (TyCon "FramedClause"))) (field "site" (TyCon "Loc"))))) ())
(DData Public "FrameDefect" () ((variant "EmptyFunction" (ConPos (TyCon "Int"))) (variant "ClauseArity" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "InvalidArmOwner" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "AlternativeBindings" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "AlternativeGuardCount" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "MissingCaptureOwner" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "FrameDefect")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EmptyFunction" (PVar "$der$a0")) (PCon "EmptyFunction" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ClauseArity" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "ClauseArity" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "InvalidArmOwner" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InvalidArmOwner" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AlternativeBindings" (PVar "$der$a0") (PVar "$der$a1")) (PCon "AlternativeBindings" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AlternativeGuardCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "AlternativeGuardCount" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "MissingCaptureOwner" (PVar "$der$a0")) (PCon "MissingCaptureOwner" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FrameDefect")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmptyFunction" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "EmptyFunction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ClauseArity" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ClauseArity ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "InvalidArmOwner" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidArmOwner ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AlternativeBindings" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AlternativeBindings ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AlternativeGuardCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AlternativeGuardCount ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "MissingCaptureOwner" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingCaptureOwner ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DImpl true "Display" ((TyCon "FrameDefect")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmptyFunction" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "EmptyFunction ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "ClauseArity" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ClauseArity ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2"))))) (arm (PCon "InvalidArmOwner" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidArmOwner ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "AlternativeBindings" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AlternativeBindings ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "AlternativeGuardCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AlternativeGuardCount ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2"))))) (arm (PCon "MissingCaptureOwner" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingCaptureOwner ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))))))))
(DTypeAlias false "Scope" () (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "SlotBinding")))
(DData Private "Planning" () ((variant "Planning" (ConNamed (field "nextFunction" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "defects" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FrameDefect"))))))) ())
(DData Private "FrameState" () ((variant "FrameState" (ConNamed (field "identity" (TyCon "Int")) (field "nextSlot" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "parent" (TyApp (TyCon "Option") (TyCon "FrameState"))) (field "captures" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Capture")))) (field "captureIndex" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Int")))) (field "captureCount" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "planning" (TyCon "Planning"))))) ())
(DData Private "ArmSlots" () ((variant "ArmSlots" (ConNamed (field "pattern" (TyCon "Scope")) (field "guards" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Scope")))))) ())
(DTypeSig false "defect" (TyFun (TyCon "FrameState") (TyFun (TyCon "FrameDefect") (TyCon "Unit"))))
(DFunDef false "defect" ((PVar "state") (PVar "fault")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "state") "planning") "defects")) (EBinOp "::" (EVar "fault") (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "state") "planning") "defects")))))
(DTypeSig false "freshState" (TyFun (TyCon "Planning") (TyFun (TyApp (TyCon "Option") (TyCon "FrameState")) (TyFun (TyCon "Int") (TyCon "FrameState")))))
(DFunDef false "freshState" ((PVar "planning") (PVar "parent") (PVar "arity")) (EBlock (DoLet false false (PVar "identity") (EUnOp "!" (EFieldAccess (EVar "planning") "nextFunction"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "planning") "nextFunction")) (EBinOp "+" (EVar "identity") (ELit (LInt 1))))) (DoExpr (ERecordCreate "FrameState" ((fa "identity" (EVar "identity")) (fa "nextSlot" (EApp (EVar "Ref") (EVar "arity"))) (fa "parent" (EVar "parent")) (fa "captures" (EApp (EVar "Ref") (EListLit))) (fa "captureIndex" (EApp (EVar "Ref") (EVar "empty"))) (fa "captureCount" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "planning" (EVar "planning")))))))
(DTypeSig false "resolveBinding" (TyFun (TyCon "FrameState") (TyFun (TyCon "SlotBinding") (TyCon "FrameRead"))))
(DFunDef false "resolveBinding" ((PVar "state") (PVar "binding")) (EBlock (DoLet false false (PVar "access") (EIf (EBinOp "==" (EFieldAccess (EVar "binding") "owner") (EFieldAccess (EVar "state") "identity")) (EApp (EVar "LocalSlot") (EFieldAccess (EVar "binding") "slot")) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EFieldAccess (EVar "binding") "owner") (EFieldAccess (EVar "binding") "slot"))) (EUnOp "!" (EFieldAccess (EVar "state") "captureIndex"))) (arm (PCon "Some" (PVar "index")) () (EApp (EVar "CaptureSlot") (EVar "index"))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "state") "parent") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EVar "MissingCaptureOwner") (EFieldAccess (EVar "binding") "name")))) (DoExpr (EApp (EVar "GlobalName") (EFieldAccess (EVar "binding") "name"))))) (arm (PCon "Some" (PVar "parent")) () (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "resolveBinding") (EVar "parent")) (EVar "binding"))) (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "captureCount"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "captureCount")) (EBinOp "+" (EVar "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "captureIndex")) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EFieldAccess (EVar "binding") "owner") (EFieldAccess (EVar "binding") "slot"))) (EVar "index")) (EUnOp "!" (EFieldAccess (EVar "state") "captureIndex"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "captures")) (EBinOp "::" (ERecordCreate "Capture" ((fa "name" (EFieldAccess (EVar "binding") "name")) (fa "source" (EFieldAccess (EVar "source") "access")) (fa "cell" (EFieldAccess (EVar "binding") "cell")))) (EUnOp "!" (EFieldAccess (EVar "state") "captures"))))) (DoExpr (EApp (EVar "CaptureSlot") (EVar "index")))))))))) (DoExpr (ERecordCreate "FrameRead" ((fa "name" (EFieldAccess (EVar "binding") "name")) (fa "access" (EVar "access")) (fa "cell" (EFieldAccess (EVar "binding") "cell")) (fa "binder" (EFieldAccess (EVar "binding") "binder")))))))
(DTypeSig false "resolveRead" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyCon "FrameRead")))))
(DFunDef false "resolveRead" ((PVar "state") (PVar "scope") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "scope")) (arm (PCon "Some" (PVar "binding")) () (EApp (EApp (EVar "resolveBinding") (EVar "state")) (EVar "binding"))) (arm (PCon "None") () (ERecordCreate "FrameRead" ((fa "name" (EVar "name")) (fa "access" (EApp (EVar "GlobalName") (EVar "name"))) (fa "cell" (EVar "False")) (fa "binder" (EVar "None")))))))
(DTypeSig false "allocate" (TyFun (TyCon "FrameState") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))) (TyCon "SlotBinding")))))
(DFunDef false "allocate" ((PVar "state") (PVar "cell") (PTuple (PVar "name") (PVar "binder"))) (EBlock (DoLet false false (PVar "slot") (EUnOp "!" (EFieldAccess (EVar "state") "nextSlot"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextSlot")) (EBinOp "+" (EVar "slot") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "slotBinding") (EVar "state")) (EVar "cell")) (EVar "slot")) (EVar "name")) (EVar "binder")))))
(DTypeSig false "slotBinding" (TyFun (TyCon "FrameState") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "SlotBinding")))))))
(DFunDef false "slotBinding" ((PVar "state") (PVar "cell") (PVar "slot") (PVar "name") (PVar "binder")) (ERecordCreate "SlotBinding" ((fa "name" (EVar "name")) (fa "owner" (EFieldAccess (EVar "state") "identity")) (fa "slot" (EVar "slot")) (fa "cell" (EVar "cell")) (fa "binder" (EVar "binder")))))
(DTypeSig false "binderId" (TyFun (TyCon "BinderId") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "binderId" ((PCon "BinderId" (PVar "moduleName") (PVar "ordinal"))) (EIf (EBinOp "<" (EVar "ordinal") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "moduleName") (EVar "ordinal")))))
(DTypeSig false "patternNames" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "patternNames" ((PVar "pat")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "id"))) (ETuple (EVar "name") (EApp (EVar "binderId") (EVar "id"))))) (EApp (EVar "patBinderIds") (EVar "pat"))))
(DTypeSig false "extend" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyCon "Scope"))))
(DFunDef false "extend" () (EApp (EVar "fold") (ELam ((PVar "scope") (PVar "binding")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "name")) (EVar "binding")) (EVar "scope")))))
(DTypeSig false "bindNames" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyCon "SlotBinding"))))))))
(DFunDef false "bindNames" ((PVar "state") (PVar "scope") (PVar "cell") (PVar "names")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EVar "map") (EApp (EApp (EVar "allocate") (EVar "state")) (EVar "cell"))) (EVar "names"))) (DoExpr (ETuple (EApp (EApp (EVar "extend") (EVar "scope")) (EVar "bindings")) (EVar "bindings")))))
(DTypeSig false "node" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "FrameRead")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FunctionFrame"))) (TyCon "FramedNode")))))))
(DFunDef false "node" ((PVar "source") (PVar "reads") (PVar "bindings") (PVar "children") (PVar "functions")) (ERecordCreate "FramedNode" ((fa "source" (EVar "source")) (fa "reads" (EVar "reads")) (fa "bindings" (EVar "bindings")) (fa "children" (EVar "children")) (fa "functions" (EVar "functions")))))
(DTypeSig false "arityOf" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "arityOf" ((PList)) (ELit (LInt 0)))
(DFunDef false "arityOf" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "length") (EVar "pats")))
(DTypeSig false "frame" (TyFun (TyCon "Planning") (TyFun (TyApp (TyCon "Option") (TyCon "FrameState")) (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "FunctionFrame")))))))
(DFunDef false "frame" ((PVar "planning") (PVar "parent") (PVar "scope") (PVar "site") (PVar "clauses")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "arityOf") (EVar "clauses"))) (DoLet false false (PVar "state") (EApp (EApp (EApp (EVar "freshState") (EVar "planning")) (EVar "parent")) (EVar "arity"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "clauses")) (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EVar "EmptyFunction") (EFieldAccess (EVar "state") "identity"))) (ELit LUnit))) (DoLet false false (PVar "framed") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "planClause") (EVar "state")) (EVar "scope")) (EVar "arity"))) (EVar "clauses"))) (DoExpr (ERecordCreate "FunctionFrame" ((fa "identity" (EFieldAccess (EVar "state") "identity")) (fa "argumentCount" (EVar "arity")) (fa "slotCount" (EUnOp "!" (EFieldAccess (EVar "state") "nextSlot"))) (fa "captures" (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "captures")))) (fa "clauses" (EVar "framed")) (fa "site" (EVar "site")))))))
(DTypeSig true "emptyFrame" (TyCon "FunctionFrame"))
(DFunDef false "emptyFrame" () (ERecordCreate "FunctionFrame" ((fa "identity" (ELit (LInt 0))) (fa "argumentCount" (ELit (LInt 0))) (fa "slotCount" (ELit (LInt 0))) (fa "captures" (EListLit)) (fa "clauses" (EListLit)) (fa "site" (EVar "noDeclLoc")))))
(DTypeSig false "planClause" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "FramedClause"))))))
(DFunDef false "planClause" ((PVar "state") (PVar "scope") (PVar "arity") (PAs "clause" (PCon "CClause" (PVar "pats") (PVar "body")))) (EBlock (DoExpr (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "pats")) (EVar "arity")) (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EApp (EApp (EVar "ClauseArity") (EFieldAccess (EVar "state") "identity")) (EVar "arity")) (EApp (EVar "length") (EVar "pats")))) (ELit LUnit))) (DoLet false false (PVar "parameters") (EApp (EApp (EVar "mapWithIndex") (EApp (EVar "parameterBindings") (EVar "state"))) (EVar "pats"))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "fold") (EVar "extend")) (EVar "scope")) (EVar "parameters"))) (DoLet false false (PVar "body2") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "inner")) (EVar "body"))) (DoExpr (ERecordCreate "FramedClause" ((fa "source" (EVar "clause")) (fa "parameters" (EVar "parameters")) (fa "body" (EVar "body2")))))))
(DTypeSig false "parameterBindings" (TyFun (TyCon "FrameState") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "SlotBinding"))))))
(DFunDef false "parameterBindings" ((PVar "state") (PVar "slot")) (ELetGroup ((lgb "go" (clause ((PCon "PVar" (PVar "name") PWild (PVar "id"))) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "slotBinding") (EVar "state")) (EVar "False")) (EVar "slot")) (EVar "name")) (EApp (EVar "binderId") (EVar "id"))))) (clause ((POr (PCon "PAnn" (PVar "pat") PWild) (PCon "PLoc" PWild (PVar "pat")))) (EApp (EVar "go") (EVar "pat"))) (clause ((PVar "pat")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "allocate") (EVar "state")) (EVar "False"))) (EApp (EVar "patternNames") (EVar "pat")))))) (EVar "go")))
(DTypeSig true "layoutFunction" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "FrameDefect"))) (TyCon "FunctionFrame")))))
(DFunDef false "layoutFunction" ((PVar "site") (PVar "clauses")) (EBlock (DoLet false false (PVar "planning") (ERecordCreate "Planning" ((fa "nextFunction" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "defects" (EApp (EVar "Ref") (EListLit)))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EVar "frame") (EVar "planning")) (EVar "None")) (EVar "empty")) (EVar "site")) (EVar "clauses"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EUnOp "!" (EFieldAccess (EVar "planning") "defects"))) (EApp (EVar "Ok") (EVar "result")) (EApp (EVar "Err") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "planning") "defects"))))))))
(DTypeSig false "planMany" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyFun (TyCon "Int") (TyCon "ChildRole")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))))))))
(DFunDef false "planMany" ((PVar "state") (PVar "scope") (PVar "role") (PVar "expressions")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "e") (PVar "rest"))) (EBlock (DoLet false false (PVar "child") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "e"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "role") (EVar "i")) (EVar "child")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "expressions"))))
(DTypeSig false "planFields" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode")))))))
(DFunDef false "planFields" ((PVar "state") (PVar "scope") (PVar "fields")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PCon "CField" PWild PWild (PVar "value")) (PVar "rest"))) (EBlock (DoLet false false (PVar "child") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "value"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "FieldValue") (EVar "i")) (EVar "child")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "fields"))))
(DTypeSig false "planNode" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyCon "FramedNode")))))
(DFunDef false "planNode" (PWild PWild (PAs "source" (PCon "CLit" PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit)) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PCon "CStatic" (PVar "inner"))) (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "inner")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CVar" (PVar "name") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit (EApp (EApp (EApp (EVar "resolveRead") (EVar "state")) (EVar "scope")) (EVar "name")))) (EListLit)) (EListLit)) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CDict" (PVar "name") (PVar "routes")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "resolveRead") (EVar "state")) (EVar "scope"))) (EBinOp "::" (EVar "name") (EApp (EApp (EVar "flatMap") (EVar "givenNames")) (EVar "routes"))))) (EListLit)) (EListLit)) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CMethod" PWild (PVar "evidence")))) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "flatMap") (EVar "givenNames")) (EBinOp "::" (EFieldAccess (EVar "evidence") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "evidence") "mePrereqs") (EFieldAccess (EVar "evidence") "meContext"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "resolveRead") (EVar "state")) (EVar "scope"))) (EVar "names"))) (EListLit)) (EListLit)) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CApp" (PVar "head") (PVar "arguments") PWild))) (EBlock (DoLet false false (PVar "hd") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "head"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EBinOp "::" (ETuple (EVar "AppHead") (EVar "hd")) (EApp (EApp (EApp (EApp (EVar "planMany") (EVar "state")) (EVar "scope")) (EVar "AppArgument")) (EVar "arguments")))) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CLam" (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "child") (EApp (EApp (EApp (EApp (EApp (EVar "frame") (EFieldAccess (EVar "state") "planning")) (EApp (EVar "Some") (EVar "state"))) (EVar "scope")) (EVar "noDeclLoc")) (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit)) (EListLit (ETuple (ELit (LInt 0)) (EVar "child")))))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CLet" (PVar "recursive") (PVar "pat") (PVar "rhs") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "inner") (PVar "bindings")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "recursive")) (EApp (EVar "patternNames") (EVar "pat")))) (DoLet false false (PVar "rhs2") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EIf (EVar "recursive") (EVar "inner") (EVar "scope"))) (EVar "rhs"))) (DoLet false false (PVar "body2") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "inner")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit (ETuple (EVar "PatternSite") (EVar "bindings")))) (EListLit (ETuple (EVar "LetRhs") (EVar "rhs2")) (ETuple (EVar "LetBody") (EVar "body2")))) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CLetGroup" (PVar "binds") (PVar "body")))) (EApp (EApp (EApp (EApp (EApp (EVar "planGroup") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "binds")) (EVar "body")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CMatch" (PVar "scrut") (PVar "arms")))) (EApp (EApp (EApp (EApp (EApp (EVar "planMatch") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "scrut")) (EVar "arms")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "planMatch") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "scrut")) (EVar "arms")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no")))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "condition"))) (DoLet false false (PVar "y") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "yes"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "no"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "Condition") (EVar "c")) (ETuple (EVar "ThenBranch") (EVar "y")) (ETuple (EVar "ElseBranch") (EVar "n")))) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CBinPrim" PWild (PVar "left") (PVar "right") PWild PWild))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "left"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "right"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "LeftOperand") (EVar "l")) (ETuple (EVar "RightOperand") (EVar "r")))) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CUnOp" PWild (PVar "value") PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "UnaryOperand") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "value"))))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CTuple" (PVar "values")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EApp (EApp (EApp (EApp (EVar "planMany") (EVar "state")) (EVar "scope")) (EVar "Element")) (EVar "values"))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CList" (PVar "values")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EApp (EApp (EApp (EApp (EVar "planMany") (EVar "state")) (EVar "scope")) (EVar "Element")) (EVar "values"))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CArray" (PVar "values")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EApp (EApp (EApp (EApp (EVar "planMany") (EVar "state")) (EVar "scope")) (EVar "Element")) (EVar "values"))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CRecord" PWild (PVar "fields")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EApp (EApp (EApp (EVar "planFields") (EVar "state")) (EVar "scope")) (EVar "fields"))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CFieldAccess" (PVar "value") PWild PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "Receiver") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "value"))))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields")))) (EApp (EApp (EApp (EApp (EApp (EVar "planUpdate") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "base")) (EVar "fields")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields")))) (EApp (EApp (EApp (EApp (EApp (EVar "planUpdate") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "base")) (EVar "fields")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "planRange") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "lo")) (EVar "hi")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "planRange") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "lo")) (EVar "hi")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CBlock" (PVar "statements")))) (EBlock (DoLet false false (PTuple (PVar "bindings") (PVar "children")) (EApp (EApp (EApp (EApp (EVar "planStatements") (EVar "state")) (EVar "scope")) (ELit (LInt 0))) (EVar "statements"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EVar "bindings")) (EVar "children")) (EListLit)))))
(DTypeSig false "planUpdate" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "FramedNode")))))))
(DFunDef false "planUpdate" ((PVar "state") (PVar "scope") (PVar "source") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EBinOp "::" (ETuple (EVar "Receiver") (EVar "receiver")) (EApp (EApp (EApp (EVar "planFields") (EVar "state")) (EVar "scope")) (EVar "fields")))) (EListLit)))))
(DTypeSig false "planRange" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "FramedNode")))))))
(DFunDef false "planRange" ((PVar "state") (PVar "scope") (PVar "source") (PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "lo"))) (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "hi"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "RangeStart") (EVar "start")) (ETuple (EVar "RangeEnd") (EVar "end")))) (EListLit)))))
(DTypeSig false "planStatements" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode")))))))))
(DFunDef false "planStatements" (PWild PWild PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "planStatements" ((PVar "state") (PVar "scope") (PVar "i") (PCons (PVar "statement") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "expression") (PVar "inner") (PVar "bindings") (PVar "rhsScope")) (EMatch (EVar "statement") (arm (PCon "CSExpr" (PVar "e")) () (ETuple (EVar "e") (EVar "scope") (EListLit) (EVar "scope"))) (arm (PCon "CSLet" (PVar "recursive") (PVar "pat") (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "next") (PVar "bindings")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "recursive")) (EApp (EVar "patternNames") (EVar "pat")))) (DoExpr (ETuple (EVar "e") (EVar "next") (EVar "bindings") (EIf (EVar "recursive") (EVar "next") (EVar "scope")))))) (arm (PCon "CSAssign" (PVar "name") (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "next") (PVar "bindings")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "False")) (EListLit (ETuple (EVar "name") (EVar "None"))))) (DoExpr (ETuple (EVar "e") (EVar "next") (EVar "bindings") (EVar "scope"))))))) (DoLet false false (PVar "value") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "rhsScope")) (EVar "expression"))) (DoLet false false (PTuple (PVar "moreBindings") (PVar "children")) (EApp (EApp (EApp (EApp (EVar "planStatements") (EVar "state")) (EVar "inner")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EApp (EVar "StatementSite") (EVar "i")) (EVar "bindings")) (EVar "moreBindings")) (EBinOp "::" (ETuple (EApp (EVar "StatementValue") (EVar "i")) (EVar "value")) (EVar "children"))))))
(DTypeSig false "planGroup" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "FramedNode")))))))
(DFunDef false "planGroup" ((PVar "state") (PVar "scope") (PVar "source") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PCon "CBind" (PVar "name") PWild PWild (PVar "id"))) (ETuple (EVar "name") (EApp (EVar "binderId") (EVar "id"))))) (EVar "binds"))) (DoLet false false (PTuple (PVar "inner") (PVar "bindings")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "True")) (EVar "names"))) (DoLet false false (PTuple (PVar "children") (PVar "functions")) (EApp (EApp (EApp (EApp (EVar "planMembers") (EVar "state")) (EVar "inner")) (ELit (LInt 0))) (EVar "binds"))) (DoLet false false (PVar "body2") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "inner")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EApp (EApp (EVar "groupBindings") (ELit (LInt 0))) (EVar "bindings"))) (EBinOp "++" (EVar "children") (EListLit (ETuple (EVar "LetBody") (EVar "body2"))))) (EVar "functions")))))
(DTypeSig false "groupBindings" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))))))
(DFunDef false "groupBindings" (PWild (PList)) (EListLit))
(DFunDef false "groupBindings" ((PVar "i") (PCons (PVar "binding") (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EVar "GroupSite") (EVar "i")) (EListLit (EVar "binding"))) (EApp (EApp (EVar "groupBindings") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "planMembers" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FunctionFrame")))))))))
(DFunDef false "planMembers" ((PVar "state") (PVar "scope") (PVar "start") (PVar "binds")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ETuple (EListLit) (EListLit))) (clause ((PVar "i") (PCons (PCon "CBind" PWild (PVar "clauses") (PVar "loc") PWild) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "functions")) (EMatch (EVar "clauses") (arm (PList (PCon "CClause" (PList) (PVar "body"))) () (ETuple (EListLit (ETuple (EApp (EVar "GroupInitializer") (EVar "i")) (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "body")))) (EListLit))) (arm PWild () (EBlock (DoLet false false (PVar "f") (EApp (EApp (EApp (EApp (EApp (EVar "frame") (EFieldAccess (EVar "state") "planning")) (EApp (EVar "Some") (EVar "state"))) (EVar "scope")) (EVar "loc")) (EVar "clauses"))) (DoExpr (ETuple (EListLit) (EListLit (ETuple (EVar "i") (EVar "f"))))))))) (DoLet false false (PTuple (PVar "moreValues") (PVar "moreFunctions")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EVar "values") (EVar "moreValues")) (EBinOp "++" (EVar "functions") (EVar "moreFunctions")))))))) (EApp (EApp (EVar "go") (EVar "start")) (EVar "binds"))))
(DTypeSig false "reuseBindings" (TyFun (TyCon "FrameState") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))) (TyApp (TyCon "List") (TyCon "SlotBinding"))))))))
(DFunDef false "reuseBindings" ((PVar "state") (PVar "arm") (PVar "phase") (PVar "existing") (PVar "names")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") PWild)) (ETuple (EVar "name") (ELit LUnit)))) (EVar "names")))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "M.keys") (EVar "wanted")) (EApp (EVar "M.keys") (EVar "existing"))) (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EApp (EVar "AlternativeBindings") (EVar "arm")) (EVar "phase"))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "existing")))) (EVar "names")))))
(DTypeSig false "armBindings" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Scope")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyCon "SlotBinding"))))))))))
(DFunDef false "armBindings" ((PVar "state") (PVar "scope") PWild PWild (PCon "None") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "False")) (EVar "names")))
(DFunDef false "armBindings" ((PVar "state") (PVar "scope") (PVar "arm") (PVar "phase") (PCon "Some" (PVar "existing")) (PVar "names")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EApp (EApp (EVar "reuseBindings") (EVar "state")) (EVar "arm")) (EVar "phase")) (EVar "existing")) (EVar "names"))) (DoExpr (ETuple (EApp (EApp (EVar "extend") (EVar "scope")) (EVar "bindings")) (EVar "bindings")))))
(DTypeSig false "bindingMap" (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyCon "Scope")))
(DFunDef false "bindingMap" ((PVar "bindings")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "binding")) (ETuple (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "name") (EVar "binding")))) (EVar "bindings"))))
(DTypeSig false "planGuards" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "ArmSlots")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Scope"))))))))))
(DFunDef false "planGuards" ((PVar "state") (PVar "scope") (PVar "arm") (PVar "start") (PVar "reuse") (PVar "guards")) (ELetGroup ((lgb "go" (clause ((PVar "scope") PWild (PList)) (ETuple (EVar "scope") (EListLit) (EListLit) (EVar "empty"))) (clause ((PVar "scope") (PVar "i") (PCons (PVar "guard") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "expression") (PVar "names")) (EMatch (EVar "guard") (arm (PCon "CGBool" (PVar "e")) () (ETuple (EVar "e") (EListLit))) (arm (PCon "CGBind" (PVar "pat") (PVar "e")) () (ETuple (EVar "e") (EApp (EVar "patternNames") (EVar "pat")))))) (DoLet false false (PVar "value") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "expression"))) (DoLet false false (PVar "existing") (EApp (EApp (EVar "map") (ELam ((PVar "slots")) (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EFieldAccess (EVar "slots") "guards")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EVar "empty"))))) (EVar "reuse"))) (DoLet false false (PTuple (PVar "inner") (PVar "bindings")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "armBindings") (EVar "state")) (EVar "scope")) (EVar "arm")) (EVar "i")) (EVar "existing")) (EVar "names"))) (DoLet false false (PTuple (PVar "out") (PVar "moreBindings") (PVar "children") (PVar "maps")) (EApp (EApp (EApp (EVar "go") (EVar "inner")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ETuple (EVar "out") (EBinOp "::" (ETuple (EApp (EApp (EVar "GuardSite") (EVar "arm")) (EVar "i")) (EVar "bindings")) (EVar "moreBindings")) (EBinOp "::" (ETuple (EApp (EApp (EVar "ArmGuard") (EVar "arm")) (EVar "i")) (EVar "value")) (EVar "children")) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (EApp (EVar "bindingMap") (EVar "bindings"))) (EVar "maps")))))))) (EApp (EApp (EApp (EVar "go") (EVar "scope")) (EVar "start")) (EVar "guards"))))
(DTypeSig false "planMatch" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "FramedNode")))))))
(DFunDef false "planMatch" ((PVar "state") (PVar "scope") (PVar "source") (PVar "scrut") (PVar "arms")) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "scrut"))) (DoLet false false (PTuple (PVar "bindings") (PVar "children")) (EApp (EApp (EApp (EApp (EApp (EVar "planArms") (EVar "state")) (EVar "scope")) (EVar "empty")) (ELit (LInt 0))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EVar "bindings")) (EBinOp "::" (ETuple (EVar "Scrutinee") (EVar "value")) (EVar "children"))) (EListLit)))))
(DTypeSig false "planArms" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "ArmSlots")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))))))))))
(DFunDef false "planArms" ((PVar "state") (PVar "scope") (PVar "owners") (PVar "start") (PVar "arms")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (ETuple (EListLit) (EListLit))) (clause ((PVar "owners") (PVar "i") (PCons (PVar "arm") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "pat") (PVar "guards") (PVar "body") (PVar "reuse")) (EMatch (EVar "arm") (arm (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) () (ETuple (EVar "pat") (EVar "guards") (EApp (EVar "Some") (EVar "body")) (EVar "None"))) (arm (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner")) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "owners"))) (DoExpr (EMatch (EVar "found") (arm (PCon "None") () (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EApp (EVar "InvalidArmOwner") (EVar "i")) (EVar "owner")))) (arm (PCon "Some" (PVar "slots")) () (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "guards")) (EApp (EVar "M.size") (EFieldAccess (EVar "slots") "guards"))) (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EApp (EApp (EVar "AlternativeGuardCount") (EVar "i")) (EApp (EVar "M.size") (EFieldAccess (EVar "slots") "guards"))) (EApp (EVar "length") (EVar "guards")))) (ELit LUnit))))) (DoExpr (ETuple (EVar "pat") (EVar "guards") (EVar "None") (EVar "found"))))))) (DoLet false false (PTuple (PVar "inner") (PVar "bindings")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "armBindings") (EVar "state")) (EVar "scope")) (EVar "i")) (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "map") (ELam ((PVar "slots")) (EFieldAccess (EVar "slots") "pattern"))) (EVar "reuse"))) (EApp (EVar "patternNames") (EVar "pat")))) (DoLet false false (PTuple (PVar "bodyScope") (PVar "guardBindings") (PVar "guardChildren") (PVar "guardMaps")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "planGuards") (EVar "state")) (EVar "inner")) (EVar "i")) (ELit (LInt 0))) (EVar "reuse")) (EVar "guards"))) (DoLet false false (PVar "bodyChild") (EMatch (EVar "body") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "expression")) () (EListLit (ETuple (EApp (EVar "ArmBody") (EVar "i")) (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "bodyScope")) (EVar "expression"))))))) (DoLet false false (PVar "owners2") (EMatch (EVar "body") (arm (PCon "None") () (EVar "owners")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (ERecordCreate "ArmSlots" ((fa "pattern" (EApp (EVar "bindingMap") (EVar "bindings"))) (fa "guards" (EVar "guardMaps"))))) (EVar "owners"))))) (DoLet false false (PTuple (PVar "moreBindings") (PVar "children")) (EApp (EApp (EApp (EVar "go") (EVar "owners2")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EApp (EVar "ArmPattern") (EVar "i")) (EVar "bindings")) (EBinOp "++" (EVar "guardBindings") (EVar "moreBindings"))) (EBinOp "++" (EBinOp "++" (EVar "guardChildren") (EVar "bodyChild")) (EVar "children")))))))) (EApp (EApp (EApp (EVar "go") (EVar "owners")) (EVar "start")) (EVar "arms"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CClause" true) (mem "CBind" true) (mem "CField" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "givenNames" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinderIds" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "BinderId" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "reverse" false))))
(DData Public "FrameAccess" () ((variant "LocalSlot" (ConPos (TyCon "Int"))) (variant "CaptureSlot" (ConPos (TyCon "Int"))) (variant "GlobalName" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "FrameAccess")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LocalSlot" (PVar "$der$a0")) (PCon "LocalSlot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CaptureSlot" (PVar "$der$a0")) (PCon "CaptureSlot" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GlobalName" (PVar "$der$a0")) (PCon "GlobalName" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FrameAccess")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LocalSlot" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LocalSlot ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CaptureSlot" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CaptureSlot ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GlobalName" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "GlobalName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "FrameRead" () ((variant "FrameRead" (ConNamed (field "name" (TyCon "String")) (field "access" (TyCon "FrameAccess")) (field "cell" (TyCon "Bool")) (field "binder" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "FrameRead")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FrameRead" ((rf "name" (PVar "$der$a0")) (rf "access" (PVar "$der$a1")) (rf "cell" (PVar "$der$a2")) (rf "binder" (PVar "$der$a3"))) false) (PRec "FrameRead" ((rf "name" (PVar "$der$b0")) (rf "access" (PVar "$der$b1")) (rf "cell" (PVar "$der$b2")) (rf "binder" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "FrameRead")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FrameRead" ((rf "name" (PVar "$der$a0")) (rf "access" (PVar "$der$a1")) (rf "cell" (PVar "$der$a2")) (rf "binder" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FrameRead {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", access = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", cell = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", binder = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Public "SlotBinding" () ((variant "SlotBinding" (ConNamed (field "name" (TyCon "String")) (field "owner" (TyCon "Int")) (field "slot" (TyCon "Int")) (field "cell" (TyCon "Bool")) (field "binder" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DImpl true "Eq" ((TyCon "SlotBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SlotBinding" ((rf "name" (PVar "$der$a0")) (rf "owner" (PVar "$der$a1")) (rf "slot" (PVar "$der$a2")) (rf "cell" (PVar "$der$a3")) (rf "binder" (PVar "$der$a4"))) false) (PRec "SlotBinding" ((rf "name" (PVar "$der$b0")) (rf "owner" (PVar "$der$b1")) (rf "slot" (PVar "$der$b2")) (rf "cell" (PVar "$der$b3")) (rf "binder" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "SlotBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SlotBinding" ((rf "name" (PVar "$der$a0")) (rf "owner" (PVar "$der$a1")) (rf "slot" (PVar "$der$a2")) (rf "cell" (PVar "$der$a3")) (rf "binder" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SlotBinding {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", owner = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", slot = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", cell = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", binder = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "Capture" () ((variant "Capture" (ConNamed (field "name" (TyCon "String")) (field "source" (TyCon "FrameAccess")) (field "cell" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "Capture")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Capture" ((rf "name" (PVar "$der$a0")) (rf "source" (PVar "$der$a1")) (rf "cell" (PVar "$der$a2"))) false) (PRec "Capture" ((rf "name" (PVar "$der$b0")) (rf "source" (PVar "$der$b1")) (rf "cell" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Capture")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Capture" ((rf "name" (PVar "$der$a0")) (rf "source" (PVar "$der$a1")) (rf "cell" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Capture {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", source = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", cell = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "ChildRole" () ((variant "AppHead" (ConPos)) (variant "AppArgument" (ConPos (TyCon "Int"))) (variant "LetRhs" (ConPos)) (variant "LetBody" (ConPos)) (variant "Scrutinee" (ConPos)) (variant "ArmGuard" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "ArmBody" (ConPos (TyCon "Int"))) (variant "Condition" (ConPos)) (variant "ThenBranch" (ConPos)) (variant "ElseBranch" (ConPos)) (variant "LeftOperand" (ConPos)) (variant "RightOperand" (ConPos)) (variant "UnaryOperand" (ConPos)) (variant "Element" (ConPos (TyCon "Int"))) (variant "FieldValue" (ConPos (TyCon "Int"))) (variant "Receiver" (ConPos)) (variant "RangeStart" (ConPos)) (variant "RangeEnd" (ConPos)) (variant "StatementValue" (ConPos (TyCon "Int"))) (variant "GroupInitializer" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "ChildRole")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AppHead") (PCon "AppHead")) () (EVar "True")) (arm (PTuple (PCon "AppArgument" (PVar "$der$a0")) (PCon "AppArgument" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LetRhs") (PCon "LetRhs")) () (EVar "True")) (arm (PTuple (PCon "LetBody") (PCon "LetBody")) () (EVar "True")) (arm (PTuple (PCon "Scrutinee") (PCon "Scrutinee")) () (EVar "True")) (arm (PTuple (PCon "ArmGuard" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ArmGuard" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ArmBody" (PVar "$der$a0")) (PCon "ArmBody" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Condition") (PCon "Condition")) () (EVar "True")) (arm (PTuple (PCon "ThenBranch") (PCon "ThenBranch")) () (EVar "True")) (arm (PTuple (PCon "ElseBranch") (PCon "ElseBranch")) () (EVar "True")) (arm (PTuple (PCon "LeftOperand") (PCon "LeftOperand")) () (EVar "True")) (arm (PTuple (PCon "RightOperand") (PCon "RightOperand")) () (EVar "True")) (arm (PTuple (PCon "UnaryOperand") (PCon "UnaryOperand")) () (EVar "True")) (arm (PTuple (PCon "Element" (PVar "$der$a0")) (PCon "Element" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "FieldValue" (PVar "$der$a0")) (PCon "FieldValue" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Receiver") (PCon "Receiver")) () (EVar "True")) (arm (PTuple (PCon "RangeStart") (PCon "RangeStart")) () (EVar "True")) (arm (PTuple (PCon "RangeEnd") (PCon "RangeEnd")) () (EVar "True")) (arm (PTuple (PCon "StatementValue" (PVar "$der$a0")) (PCon "StatementValue" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GroupInitializer" (PVar "$der$a0")) (PCon "GroupInitializer" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ChildRole")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "AppHead") () (ELit (LString "AppHead"))) (arm (PCon "AppArgument" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AppArgument ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LetRhs") () (ELit (LString "LetRhs"))) (arm (PCon "LetBody") () (ELit (LString "LetBody"))) (arm (PCon "Scrutinee") () (ELit (LString "Scrutinee"))) (arm (PCon "ArmGuard" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ArmGuard ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ArmBody" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ArmBody ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Condition") () (ELit (LString "Condition"))) (arm (PCon "ThenBranch") () (ELit (LString "ThenBranch"))) (arm (PCon "ElseBranch") () (ELit (LString "ElseBranch"))) (arm (PCon "LeftOperand") () (ELit (LString "LeftOperand"))) (arm (PCon "RightOperand") () (ELit (LString "RightOperand"))) (arm (PCon "UnaryOperand") () (ELit (LString "UnaryOperand"))) (arm (PCon "Element" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Element ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "FieldValue" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "FieldValue ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Receiver") () (ELit (LString "Receiver"))) (arm (PCon "RangeStart") () (ELit (LString "RangeStart"))) (arm (PCon "RangeEnd") () (ELit (LString "RangeEnd"))) (arm (PCon "StatementValue" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "StatementValue ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GroupInitializer" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "GroupInitializer ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "BindingSite" () ((variant "PatternSite" (ConPos)) (variant "GroupSite" (ConPos (TyCon "Int"))) (variant "GuardSite" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "ArmPattern" (ConPos (TyCon "Int"))) (variant "StatementSite" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "BindingSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PatternSite") (PCon "PatternSite")) () (EVar "True")) (arm (PTuple (PCon "GroupSite" (PVar "$der$a0")) (PCon "GroupSite" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GuardSite" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GuardSite" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ArmPattern" (PVar "$der$a0")) (PCon "ArmPattern" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "StatementSite" (PVar "$der$a0")) (PCon "StatementSite" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "BindingSite")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PatternSite") () (ELit (LString "PatternSite"))) (arm (PCon "GroupSite" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "GroupSite ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GuardSite" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GuardSite ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ArmPattern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ArmPattern ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "StatementSite" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "StatementSite ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "FramedNode" () ((variant "FramedNode" (ConNamed (field "source" (TyCon "CExpr")) (field "reads" (TyApp (TyCon "List") (TyCon "FrameRead"))) (field "bindings" (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding"))))) (field "children" (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode")))) (field "functions" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FunctionFrame"))))))) ())
(DData Public "FramedClause" () ((variant "FramedClause" (ConNamed (field "source" (TyCon "CClause")) (field "parameters" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (field "body" (TyCon "FramedNode"))))) ())
(DData Public "FunctionFrame" () ((variant "FunctionFrame" (ConNamed (field "identity" (TyCon "Int")) (field "argumentCount" (TyCon "Int")) (field "slotCount" (TyCon "Int")) (field "captures" (TyApp (TyCon "List") (TyCon "Capture"))) (field "clauses" (TyApp (TyCon "List") (TyCon "FramedClause"))) (field "site" (TyCon "Loc"))))) ())
(DData Public "FrameDefect" () ((variant "EmptyFunction" (ConPos (TyCon "Int"))) (variant "ClauseArity" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "InvalidArmOwner" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "AlternativeBindings" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "AlternativeGuardCount" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "MissingCaptureOwner" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "FrameDefect")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EmptyFunction" (PVar "$der$a0")) (PCon "EmptyFunction" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ClauseArity" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "ClauseArity" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "InvalidArmOwner" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InvalidArmOwner" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AlternativeBindings" (PVar "$der$a0") (PVar "$der$a1")) (PCon "AlternativeBindings" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AlternativeGuardCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "AlternativeGuardCount" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "MissingCaptureOwner" (PVar "$der$a0")) (PCon "MissingCaptureOwner" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FrameDefect")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmptyFunction" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "EmptyFunction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ClauseArity" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ClauseArity ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "InvalidArmOwner" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidArmOwner ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AlternativeBindings" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AlternativeBindings ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AlternativeGuardCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AlternativeGuardCount ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "MissingCaptureOwner" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingCaptureOwner ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DImpl true "Display" ((TyCon "FrameDefect")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmptyFunction" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "EmptyFunction ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "ClauseArity" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ClauseArity ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2"))))) (arm (PCon "InvalidArmOwner" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidArmOwner ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "AlternativeBindings" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AlternativeBindings ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "AlternativeGuardCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AlternativeGuardCount ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2"))))) (arm (PCon "MissingCaptureOwner" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingCaptureOwner ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))))))))
(DTypeAlias false "Scope" () (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "SlotBinding")))
(DData Private "Planning" () ((variant "Planning" (ConNamed (field "nextFunction" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "defects" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FrameDefect"))))))) ())
(DData Private "FrameState" () ((variant "FrameState" (ConNamed (field "identity" (TyCon "Int")) (field "nextSlot" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "parent" (TyApp (TyCon "Option") (TyCon "FrameState"))) (field "captures" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Capture")))) (field "captureIndex" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Int")))) (field "captureCount" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "planning" (TyCon "Planning"))))) ())
(DData Private "ArmSlots" () ((variant "ArmSlots" (ConNamed (field "pattern" (TyCon "Scope")) (field "guards" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Scope")))))) ())
(DTypeSig false "defect" (TyFun (TyCon "FrameState") (TyFun (TyCon "FrameDefect") (TyCon "Unit"))))
(DFunDef false "defect" ((PVar "state") (PVar "fault")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "state") "planning") "defects")) (EBinOp "::" (EVar "fault") (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "state") "planning") "defects")))))
(DTypeSig false "freshState" (TyFun (TyCon "Planning") (TyFun (TyApp (TyCon "Option") (TyCon "FrameState")) (TyFun (TyCon "Int") (TyCon "FrameState")))))
(DFunDef false "freshState" ((PVar "planning") (PVar "parent") (PVar "arity")) (EBlock (DoLet false false (PVar "identity") (EUnOp "!" (EFieldAccess (EVar "planning") "nextFunction"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "planning") "nextFunction")) (EBinOp "+" (EVar "identity") (ELit (LInt 1))))) (DoExpr (ERecordCreate "FrameState" ((fa "identity" (EVar "identity")) (fa "nextSlot" (EApp (EVar "Ref") (EVar "arity"))) (fa "parent" (EVar "parent")) (fa "captures" (EApp (EVar "Ref") (EListLit))) (fa "captureIndex" (EApp (EVar "Ref") (EMethodRef "empty"))) (fa "captureCount" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "planning" (EVar "planning")))))))
(DTypeSig false "resolveBinding" (TyFun (TyCon "FrameState") (TyFun (TyCon "SlotBinding") (TyCon "FrameRead"))))
(DFunDef false "resolveBinding" ((PVar "state") (PVar "binding")) (EBlock (DoLet false false (PVar "access") (EIf (EBinOp "==" (EFieldAccess (EVar "binding") "owner") (EFieldAccess (EVar "state") "identity")) (EApp (EVar "LocalSlot") (EFieldAccess (EVar "binding") "slot")) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EFieldAccess (EVar "binding") "owner") (EFieldAccess (EVar "binding") "slot"))) (EUnOp "!" (EFieldAccess (EVar "state") "captureIndex"))) (arm (PCon "Some" (PVar "index")) () (EApp (EVar "CaptureSlot") (EMethodRef "index"))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "state") "parent") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EVar "MissingCaptureOwner") (EFieldAccess (EVar "binding") "name")))) (DoExpr (EApp (EVar "GlobalName") (EFieldAccess (EVar "binding") "name"))))) (arm (PCon "Some" (PVar "parent")) () (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "resolveBinding") (EVar "parent")) (EVar "binding"))) (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "captureCount"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "captureCount")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "captureIndex")) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EFieldAccess (EVar "binding") "owner") (EFieldAccess (EVar "binding") "slot"))) (EMethodRef "index")) (EUnOp "!" (EFieldAccess (EVar "state") "captureIndex"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "captures")) (EBinOp "::" (ERecordCreate "Capture" ((fa "name" (EFieldAccess (EVar "binding") "name")) (fa "source" (EFieldAccess (EVar "source") "access")) (fa "cell" (EFieldAccess (EVar "binding") "cell")))) (EUnOp "!" (EFieldAccess (EVar "state") "captures"))))) (DoExpr (EApp (EVar "CaptureSlot") (EMethodRef "index")))))))))) (DoExpr (ERecordCreate "FrameRead" ((fa "name" (EFieldAccess (EVar "binding") "name")) (fa "access" (EVar "access")) (fa "cell" (EFieldAccess (EVar "binding") "cell")) (fa "binder" (EFieldAccess (EVar "binding") "binder")))))))
(DTypeSig false "resolveRead" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyCon "FrameRead")))))
(DFunDef false "resolveRead" ((PVar "state") (PVar "scope") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "scope")) (arm (PCon "Some" (PVar "binding")) () (EApp (EApp (EVar "resolveBinding") (EVar "state")) (EVar "binding"))) (arm (PCon "None") () (ERecordCreate "FrameRead" ((fa "name" (EVar "name")) (fa "access" (EApp (EVar "GlobalName") (EVar "name"))) (fa "cell" (EVar "False")) (fa "binder" (EVar "None")))))))
(DTypeSig false "allocate" (TyFun (TyCon "FrameState") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))) (TyCon "SlotBinding")))))
(DFunDef false "allocate" ((PVar "state") (PVar "cell") (PTuple (PVar "name") (PVar "binder"))) (EBlock (DoLet false false (PVar "slot") (EUnOp "!" (EFieldAccess (EVar "state") "nextSlot"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextSlot")) (EBinOp "+" (EVar "slot") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "slotBinding") (EVar "state")) (EVar "cell")) (EVar "slot")) (EVar "name")) (EVar "binder")))))
(DTypeSig false "slotBinding" (TyFun (TyCon "FrameState") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "SlotBinding")))))))
(DFunDef false "slotBinding" ((PVar "state") (PVar "cell") (PVar "slot") (PVar "name") (PVar "binder")) (ERecordCreate "SlotBinding" ((fa "name" (EVar "name")) (fa "owner" (EFieldAccess (EVar "state") "identity")) (fa "slot" (EVar "slot")) (fa "cell" (EVar "cell")) (fa "binder" (EVar "binder")))))
(DTypeSig false "binderId" (TyFun (TyCon "BinderId") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "binderId" ((PCon "BinderId" (PVar "moduleName") (PVar "ordinal"))) (EIf (EBinOp "<" (EVar "ordinal") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "moduleName") (EVar "ordinal")))))
(DTypeSig false "patternNames" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "patternNames" ((PVar "pat")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "id"))) (ETuple (EVar "name") (EApp (EVar "binderId") (EVar "id"))))) (EApp (EVar "patBinderIds") (EVar "pat"))))
(DTypeSig false "extend" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyCon "Scope"))))
(DFunDef false "extend" () (EApp (EMethodRef "fold") (ELam ((PVar "scope") (PVar "binding")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "name")) (EVar "binding")) (EVar "scope")))))
(DTypeSig false "bindNames" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyCon "SlotBinding"))))))))
(DFunDef false "bindNames" ((PVar "state") (PVar "scope") (PVar "cell") (PVar "names")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "allocate") (EVar "state")) (EVar "cell"))) (EVar "names"))) (DoExpr (ETuple (EApp (EApp (EVar "extend") (EVar "scope")) (EVar "bindings")) (EVar "bindings")))))
(DTypeSig false "node" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "FrameRead")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FunctionFrame"))) (TyCon "FramedNode")))))))
(DFunDef false "node" ((PVar "source") (PVar "reads") (PVar "bindings") (PVar "children") (PVar "functions")) (ERecordCreate "FramedNode" ((fa "source" (EVar "source")) (fa "reads" (EVar "reads")) (fa "bindings" (EVar "bindings")) (fa "children" (EVar "children")) (fa "functions" (EVar "functions")))))
(DTypeSig false "arityOf" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "arityOf" ((PList)) (ELit (LInt 0)))
(DFunDef false "arityOf" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EMethodRef "length") (EVar "pats")))
(DTypeSig false "frame" (TyFun (TyCon "Planning") (TyFun (TyApp (TyCon "Option") (TyCon "FrameState")) (TyFun (TyCon "Scope") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "FunctionFrame")))))))
(DFunDef false "frame" ((PVar "planning") (PVar "parent") (PVar "scope") (PVar "site") (PVar "clauses")) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "arityOf") (EVar "clauses"))) (DoLet false false (PVar "state") (EApp (EApp (EApp (EVar "freshState") (EVar "planning")) (EVar "parent")) (EVar "arity"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "clauses")) (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EVar "EmptyFunction") (EFieldAccess (EVar "state") "identity"))) (ELit LUnit))) (DoLet false false (PVar "framed") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "planClause") (EVar "state")) (EVar "scope")) (EVar "arity"))) (EVar "clauses"))) (DoExpr (ERecordCreate "FunctionFrame" ((fa "identity" (EFieldAccess (EVar "state") "identity")) (fa "argumentCount" (EVar "arity")) (fa "slotCount" (EUnOp "!" (EFieldAccess (EVar "state") "nextSlot"))) (fa "captures" (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "captures")))) (fa "clauses" (EVar "framed")) (fa "site" (EVar "site")))))))
(DTypeSig true "emptyFrame" (TyCon "FunctionFrame"))
(DFunDef false "emptyFrame" () (ERecordCreate "FunctionFrame" ((fa "identity" (ELit (LInt 0))) (fa "argumentCount" (ELit (LInt 0))) (fa "slotCount" (ELit (LInt 0))) (fa "captures" (EListLit)) (fa "clauses" (EListLit)) (fa "site" (EVar "noDeclLoc")))))
(DTypeSig false "planClause" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "FramedClause"))))))
(DFunDef false "planClause" ((PVar "state") (PVar "scope") (PVar "arity") (PAs "clause" (PCon "CClause" (PVar "pats") (PVar "body")))) (EBlock (DoExpr (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "pats")) (EVar "arity")) (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EApp (EApp (EVar "ClauseArity") (EFieldAccess (EVar "state") "identity")) (EVar "arity")) (EApp (EMethodRef "length") (EVar "pats")))) (ELit LUnit))) (DoLet false false (PVar "parameters") (EApp (EApp (EVar "mapWithIndex") (EApp (EVar "parameterBindings") (EVar "state"))) (EVar "pats"))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EMethodRef "fold") (EVar "extend")) (EVar "scope")) (EVar "parameters"))) (DoLet false false (PVar "body2") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "inner")) (EVar "body"))) (DoExpr (ERecordCreate "FramedClause" ((fa "source" (EVar "clause")) (fa "parameters" (EVar "parameters")) (fa "body" (EVar "body2")))))))
(DTypeSig false "parameterBindings" (TyFun (TyCon "FrameState") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "SlotBinding"))))))
(DFunDef false "parameterBindings" ((PVar "state") (PVar "slot")) (ELetGroup ((lgb "go" (clause ((PCon "PVar" (PVar "name") PWild (PVar "id"))) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "slotBinding") (EVar "state")) (EVar "False")) (EVar "slot")) (EVar "name")) (EApp (EVar "binderId") (EVar "id"))))) (clause ((POr (PCon "PAnn" (PVar "pat") PWild) (PCon "PLoc" PWild (PVar "pat")))) (EApp (EVar "go") (EVar "pat"))) (clause ((PVar "pat")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "allocate") (EVar "state")) (EVar "False"))) (EApp (EVar "patternNames") (EVar "pat")))))) (EVar "go")))
(DTypeSig true "layoutFunction" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "FrameDefect"))) (TyCon "FunctionFrame")))))
(DFunDef false "layoutFunction" ((PVar "site") (PVar "clauses")) (EBlock (DoLet false false (PVar "planning") (ERecordCreate "Planning" ((fa "nextFunction" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "defects" (EApp (EVar "Ref") (EListLit)))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EVar "frame") (EVar "planning")) (EVar "None")) (EMethodRef "empty")) (EVar "site")) (EVar "clauses"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EUnOp "!" (EFieldAccess (EVar "planning") "defects"))) (EApp (EVar "Ok") (EVar "result")) (EApp (EVar "Err") (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "planning") "defects"))))))))
(DTypeSig false "planMany" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyFun (TyCon "Int") (TyCon "ChildRole")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))))))))
(DFunDef false "planMany" ((PVar "state") (PVar "scope") (PVar "role") (PVar "expressions")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "e") (PVar "rest"))) (EBlock (DoLet false false (PVar "child") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "e"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "role") (EVar "i")) (EVar "child")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "expressions"))))
(DTypeSig false "planFields" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode")))))))
(DFunDef false "planFields" ((PVar "state") (PVar "scope") (PVar "fields")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PCon "CField" PWild PWild (PVar "value")) (PVar "rest"))) (EBlock (DoLet false false (PVar "child") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "value"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "FieldValue") (EVar "i")) (EVar "child")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "fields"))))
(DTypeSig false "planNode" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyCon "FramedNode")))))
(DFunDef false "planNode" (PWild PWild (PAs "source" (PCon "CLit" PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit)) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PCon "CStatic" (PVar "inner"))) (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "inner")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CVar" (PVar "name") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit (EApp (EApp (EApp (EVar "resolveRead") (EVar "state")) (EVar "scope")) (EVar "name")))) (EListLit)) (EListLit)) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CDict" (PVar "name") (PVar "routes")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "resolveRead") (EVar "state")) (EVar "scope"))) (EBinOp "::" (EVar "name") (EApp (EApp (EDictApp "flatMap") (EVar "givenNames")) (EVar "routes"))))) (EListLit)) (EListLit)) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CMethod" PWild (PVar "evidence")))) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EDictApp "flatMap") (EVar "givenNames")) (EBinOp "::" (EFieldAccess (EVar "evidence") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "evidence") "mePrereqs") (EFieldAccess (EVar "evidence") "meContext"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "resolveRead") (EVar "state")) (EVar "scope"))) (EVar "names"))) (EListLit)) (EListLit)) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CApp" (PVar "head") (PVar "arguments") PWild))) (EBlock (DoLet false false (PVar "hd") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "head"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EBinOp "::" (ETuple (EVar "AppHead") (EVar "hd")) (EApp (EApp (EApp (EApp (EVar "planMany") (EVar "state")) (EVar "scope")) (EVar "AppArgument")) (EVar "arguments")))) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CLam" (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "child") (EApp (EApp (EApp (EApp (EApp (EVar "frame") (EFieldAccess (EVar "state") "planning")) (EApp (EVar "Some") (EVar "state"))) (EVar "scope")) (EVar "noDeclLoc")) (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit)) (EListLit (ETuple (ELit (LInt 0)) (EVar "child")))))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CLet" (PVar "recursive") (PVar "pat") (PVar "rhs") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "inner") (PVar "bindings")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "recursive")) (EApp (EVar "patternNames") (EVar "pat")))) (DoLet false false (PVar "rhs2") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EIf (EVar "recursive") (EVar "inner") (EVar "scope"))) (EVar "rhs"))) (DoLet false false (PVar "body2") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "inner")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit (ETuple (EVar "PatternSite") (EVar "bindings")))) (EListLit (ETuple (EVar "LetRhs") (EVar "rhs2")) (ETuple (EVar "LetBody") (EVar "body2")))) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CLetGroup" (PVar "binds") (PVar "body")))) (EApp (EApp (EApp (EApp (EApp (EVar "planGroup") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "binds")) (EVar "body")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CMatch" (PVar "scrut") (PVar "arms")))) (EApp (EApp (EApp (EApp (EApp (EVar "planMatch") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "scrut")) (EVar "arms")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "planMatch") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "scrut")) (EVar "arms")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CIf" (PVar "condition") (PVar "yes") (PVar "no")))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "condition"))) (DoLet false false (PVar "y") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "yes"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "no"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "Condition") (EVar "c")) (ETuple (EVar "ThenBranch") (EVar "y")) (ETuple (EVar "ElseBranch") (EVar "n")))) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CBinPrim" PWild (PVar "left") (PVar "right") PWild PWild))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "left"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "right"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "LeftOperand") (EVar "l")) (ETuple (EVar "RightOperand") (EVar "r")))) (EListLit)))))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CUnOp" PWild (PVar "value") PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "UnaryOperand") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "value"))))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CTuple" (PVar "values")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EApp (EApp (EApp (EApp (EVar "planMany") (EVar "state")) (EVar "scope")) (EVar "Element")) (EVar "values"))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CList" (PVar "values")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EApp (EApp (EApp (EApp (EVar "planMany") (EVar "state")) (EVar "scope")) (EVar "Element")) (EVar "values"))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CArray" (PVar "values")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EApp (EApp (EApp (EApp (EVar "planMany") (EVar "state")) (EVar "scope")) (EVar "Element")) (EVar "values"))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CRecord" PWild (PVar "fields")))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EApp (EApp (EApp (EVar "planFields") (EVar "state")) (EVar "scope")) (EVar "fields"))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CFieldAccess" (PVar "value") PWild PWild PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "Receiver") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "value"))))) (EListLit)))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields")))) (EApp (EApp (EApp (EApp (EApp (EVar "planUpdate") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "base")) (EVar "fields")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields")))) (EApp (EApp (EApp (EApp (EApp (EVar "planUpdate") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "base")) (EVar "fields")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "planRange") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "lo")) (EVar "hi")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild))) (EApp (EApp (EApp (EApp (EApp (EVar "planRange") (EVar "state")) (EVar "scope")) (EVar "source")) (EVar "lo")) (EVar "hi")))
(DFunDef false "planNode" ((PVar "state") (PVar "scope") (PAs "source" (PCon "CBlock" (PVar "statements")))) (EBlock (DoLet false false (PTuple (PVar "bindings") (PVar "children")) (EApp (EApp (EApp (EApp (EVar "planStatements") (EVar "state")) (EVar "scope")) (ELit (LInt 0))) (EVar "statements"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EVar "bindings")) (EVar "children")) (EListLit)))))
(DTypeSig false "planUpdate" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "FramedNode")))))))
(DFunDef false "planUpdate" ((PVar "state") (PVar "scope") (PVar "source") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EBinOp "::" (ETuple (EVar "Receiver") (EVar "receiver")) (EApp (EApp (EApp (EVar "planFields") (EVar "state")) (EVar "scope")) (EVar "fields")))) (EListLit)))))
(DTypeSig false "planRange" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "FramedNode")))))))
(DFunDef false "planRange" ((PVar "state") (PVar "scope") (PVar "source") (PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "start") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "lo"))) (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "hi"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EListLit)) (EListLit (ETuple (EVar "RangeStart") (EVar "start")) (ETuple (EVar "RangeEnd") (EVar "end")))) (EListLit)))))
(DTypeSig false "planStatements" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode")))))))))
(DFunDef false "planStatements" (PWild PWild PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "planStatements" ((PVar "state") (PVar "scope") (PVar "i") (PCons (PVar "statement") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "expression") (PVar "inner") (PVar "bindings") (PVar "rhsScope")) (EMatch (EVar "statement") (arm (PCon "CSExpr" (PVar "e")) () (ETuple (EVar "e") (EVar "scope") (EListLit) (EVar "scope"))) (arm (PCon "CSLet" (PVar "recursive") (PVar "pat") (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "next") (PVar "bindings")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "recursive")) (EApp (EVar "patternNames") (EVar "pat")))) (DoExpr (ETuple (EVar "e") (EVar "next") (EVar "bindings") (EIf (EVar "recursive") (EVar "next") (EVar "scope")))))) (arm (PCon "CSAssign" (PVar "name") (PVar "e")) () (EBlock (DoLet false false (PTuple (PVar "next") (PVar "bindings")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "False")) (EListLit (ETuple (EVar "name") (EVar "None"))))) (DoExpr (ETuple (EVar "e") (EVar "next") (EVar "bindings") (EVar "scope"))))))) (DoLet false false (PVar "value") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "rhsScope")) (EVar "expression"))) (DoLet false false (PTuple (PVar "moreBindings") (PVar "children")) (EApp (EApp (EApp (EApp (EVar "planStatements") (EVar "state")) (EVar "inner")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EApp (EVar "StatementSite") (EVar "i")) (EVar "bindings")) (EVar "moreBindings")) (EBinOp "::" (ETuple (EApp (EVar "StatementValue") (EVar "i")) (EVar "value")) (EVar "children"))))))
(DTypeSig false "planGroup" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "FramedNode")))))))
(DFunDef false "planGroup" ((PVar "state") (PVar "scope") (PVar "source") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PCon "CBind" (PVar "name") PWild PWild (PVar "id"))) (ETuple (EVar "name") (EApp (EVar "binderId") (EVar "id"))))) (EVar "binds"))) (DoLet false false (PTuple (PVar "inner") (PVar "bindings")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "True")) (EVar "names"))) (DoLet false false (PTuple (PVar "children") (PVar "functions")) (EApp (EApp (EApp (EApp (EVar "planMembers") (EVar "state")) (EVar "inner")) (ELit (LInt 0))) (EVar "binds"))) (DoLet false false (PVar "body2") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "inner")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EApp (EApp (EVar "groupBindings") (ELit (LInt 0))) (EVar "bindings"))) (EBinOp "++" (EVar "children") (EListLit (ETuple (EVar "LetBody") (EVar "body2"))))) (EVar "functions")))))
(DTypeSig false "groupBindings" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))))))
(DFunDef false "groupBindings" (PWild (PList)) (EListLit))
(DFunDef false "groupBindings" ((PVar "i") (PCons (PVar "binding") (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EVar "GroupSite") (EVar "i")) (EListLit (EVar "binding"))) (EApp (EApp (EVar "groupBindings") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "planMembers" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FunctionFrame")))))))))
(DFunDef false "planMembers" ((PVar "state") (PVar "scope") (PVar "start") (PVar "binds")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ETuple (EListLit) (EListLit))) (clause ((PVar "i") (PCons (PCon "CBind" PWild (PVar "clauses") (PVar "loc") PWild) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "functions")) (EMatch (EVar "clauses") (arm (PList (PCon "CClause" (PList) (PVar "body"))) () (ETuple (EListLit (ETuple (EApp (EVar "GroupInitializer") (EVar "i")) (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "body")))) (EListLit))) (arm PWild () (EBlock (DoLet false false (PVar "f") (EApp (EApp (EApp (EApp (EApp (EVar "frame") (EFieldAccess (EVar "state") "planning")) (EApp (EVar "Some") (EVar "state"))) (EVar "scope")) (EVar "loc")) (EVar "clauses"))) (DoExpr (ETuple (EListLit) (EListLit (ETuple (EVar "i") (EVar "f"))))))))) (DoLet false false (PTuple (PVar "moreValues") (PVar "moreFunctions")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EVar "values") (EVar "moreValues")) (EBinOp "++" (EVar "functions") (EVar "moreFunctions")))))))) (EApp (EApp (EVar "go") (EVar "start")) (EVar "binds"))))
(DTypeSig false "reuseBindings" (TyFun (TyCon "FrameState") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))) (TyApp (TyCon "List") (TyCon "SlotBinding"))))))))
(DFunDef false "reuseBindings" ((PVar "state") (PVar "arm") (PVar "phase") (PVar "existing") (PVar "names")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") PWild)) (ETuple (EVar "name") (ELit LUnit)))) (EVar "names")))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "M.keys") (EVar "wanted")) (EApp (EVar "M.keys") (EVar "existing"))) (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EApp (EVar "AlternativeBindings") (EVar "arm")) (EVar "phase"))) (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "existing")))) (EVar "names")))))
(DTypeSig false "armBindings" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Scope")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int"))))) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyCon "SlotBinding"))))))))))
(DFunDef false "armBindings" ((PVar "state") (PVar "scope") PWild PWild (PCon "None") (PVar "names")) (EApp (EApp (EApp (EApp (EVar "bindNames") (EVar "state")) (EVar "scope")) (EVar "False")) (EVar "names")))
(DFunDef false "armBindings" ((PVar "state") (PVar "scope") (PVar "arm") (PVar "phase") (PCon "Some" (PVar "existing")) (PVar "names")) (EBlock (DoLet false false (PVar "bindings") (EApp (EApp (EApp (EApp (EApp (EVar "reuseBindings") (EVar "state")) (EVar "arm")) (EVar "phase")) (EVar "existing")) (EVar "names"))) (DoExpr (ETuple (EApp (EApp (EVar "extend") (EVar "scope")) (EVar "bindings")) (EVar "bindings")))))
(DTypeSig false "bindingMap" (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyCon "Scope")))
(DFunDef false "bindingMap" ((PVar "bindings")) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "binding")) (ETuple (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "name") (EVar "binding")))) (EVar "bindings"))))
(DTypeSig false "planGuards" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "ArmSlots")) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyCon "Scope") (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Scope"))))))))))
(DFunDef false "planGuards" ((PVar "state") (PVar "scope") (PVar "arm") (PVar "start") (PVar "reuse") (PVar "guards")) (ELetGroup ((lgb "go" (clause ((PVar "scope") PWild (PList)) (ETuple (EVar "scope") (EListLit) (EListLit) (EMethodRef "empty"))) (clause ((PVar "scope") (PVar "i") (PCons (PVar "guard") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "expression") (PVar "names")) (EMatch (EDictApp "guard") (arm (PCon "CGBool" (PVar "e")) () (ETuple (EVar "e") (EListLit))) (arm (PCon "CGBind" (PVar "pat") (PVar "e")) () (ETuple (EVar "e") (EApp (EVar "patternNames") (EVar "pat")))))) (DoLet false false (PVar "value") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "expression"))) (DoLet false false (PVar "existing") (EApp (EApp (EMethodRef "map") (ELam ((PVar "slots")) (EMatch (EApp (EApp (EVar "M.get") (EVar "i")) (EFieldAccess (EVar "slots") "guards")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EMethodRef "empty"))))) (EVar "reuse"))) (DoLet false false (PTuple (PVar "inner") (PVar "bindings")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "armBindings") (EVar "state")) (EVar "scope")) (EVar "arm")) (EVar "i")) (EVar "existing")) (EVar "names"))) (DoLet false false (PTuple (PVar "out") (PVar "moreBindings") (PVar "children") (PVar "maps")) (EApp (EApp (EApp (EVar "go") (EVar "inner")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ETuple (EVar "out") (EBinOp "::" (ETuple (EApp (EApp (EVar "GuardSite") (EVar "arm")) (EVar "i")) (EVar "bindings")) (EVar "moreBindings")) (EBinOp "::" (ETuple (EApp (EApp (EVar "ArmGuard") (EVar "arm")) (EVar "i")) (EVar "value")) (EVar "children")) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (EApp (EVar "bindingMap") (EVar "bindings"))) (EVar "maps")))))))) (EApp (EApp (EApp (EVar "go") (EVar "scope")) (EVar "start")) (EVar "guards"))))
(DTypeSig false "planMatch" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "FramedNode")))))))
(DFunDef false "planMatch" ((PVar "state") (PVar "scope") (PVar "source") (PVar "scrut") (PVar "arms")) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "scope")) (EVar "scrut"))) (DoLet false false (PTuple (PVar "bindings") (PVar "children")) (EApp (EApp (EApp (EApp (EApp (EVar "planArms") (EVar "state")) (EVar "scope")) (EMethodRef "empty")) (ELit (LInt 0))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "node") (EVar "source")) (EListLit)) (EVar "bindings")) (EBinOp "::" (ETuple (EVar "Scrutinee") (EVar "value")) (EVar "children"))) (EListLit)))))
(DTypeSig false "planArms" (TyFun (TyCon "FrameState") (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "ArmSlots")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "BindingSite") (TyApp (TyCon "List") (TyCon "SlotBinding")))) (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))))))))))
(DFunDef false "planArms" ((PVar "state") (PVar "scope") (PVar "owners") (PVar "start") (PVar "arms")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (ETuple (EListLit) (EListLit))) (clause ((PVar "owners") (PVar "i") (PCons (PVar "arm") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "pat") (PVar "guards") (PVar "body") (PVar "reuse")) (EMatch (EVar "arm") (arm (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body")) () (ETuple (EVar "pat") (EVar "guards") (EApp (EVar "Some") (EVar "body")) (EVar "None"))) (arm (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner")) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "owners"))) (DoExpr (EMatch (EVar "found") (arm (PCon "None") () (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EApp (EVar "InvalidArmOwner") (EVar "i")) (EVar "owner")))) (arm (PCon "Some" (PVar "slots")) () (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "guards")) (EApp (EVar "M.size") (EFieldAccess (EVar "slots") "guards"))) (EApp (EApp (EVar "defect") (EVar "state")) (EApp (EApp (EApp (EVar "AlternativeGuardCount") (EVar "i")) (EApp (EVar "M.size") (EFieldAccess (EVar "slots") "guards"))) (EApp (EMethodRef "length") (EVar "guards")))) (ELit LUnit))))) (DoExpr (ETuple (EVar "pat") (EVar "guards") (EVar "None") (EVar "found"))))))) (DoLet false false (PTuple (PVar "inner") (PVar "bindings")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "armBindings") (EVar "state")) (EVar "scope")) (EVar "i")) (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slots")) (EFieldAccess (EVar "slots") "pattern"))) (EVar "reuse"))) (EApp (EVar "patternNames") (EVar "pat")))) (DoLet false false (PTuple (PVar "bodyScope") (PVar "guardBindings") (PVar "guardChildren") (PVar "guardMaps")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "planGuards") (EVar "state")) (EVar "inner")) (EVar "i")) (ELit (LInt 0))) (EVar "reuse")) (EVar "guards"))) (DoLet false false (PVar "bodyChild") (EMatch (EVar "body") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "expression")) () (EListLit (ETuple (EApp (EVar "ArmBody") (EVar "i")) (EApp (EApp (EApp (EVar "planNode") (EVar "state")) (EVar "bodyScope")) (EVar "expression"))))))) (DoLet false false (PVar "owners2") (EMatch (EVar "body") (arm (PCon "None") () (EVar "owners")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (ERecordCreate "ArmSlots" ((fa "pattern" (EApp (EVar "bindingMap") (EVar "bindings"))) (fa "guards" (EVar "guardMaps"))))) (EVar "owners"))))) (DoLet false false (PTuple (PVar "moreBindings") (PVar "children")) (EApp (EApp (EApp (EVar "go") (EVar "owners2")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EApp (EVar "ArmPattern") (EVar "i")) (EVar "bindings")) (EBinOp "++" (EVar "guardBindings") (EVar "moreBindings"))) (EBinOp "++" (EBinOp "++" (EVar "guardChildren") (EVar "bodyChild")) (EVar "children")))))))) (EApp (EApp (EApp (EVar "go") (EVar "owners")) (EVar "start")) (EVar "arms"))))
