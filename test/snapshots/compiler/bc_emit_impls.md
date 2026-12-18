# META
source_lines=370
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.*
import backend.bc_frames.{layoutFunction}
import backend.bc_object.{BytecodeObject, Reference(..), FunctionCode(..)}
import backend.bc_asm.{AsmItem(..), AsmOperand(..), assemble}
import backend.emit_plan.{EmitPlan, MethodSlot, SlotCallee, InstanceTable}
import backend.impl_groups.{ImplClauseGroup}
import ir.core_ir.{
  CProgram(..), implOwner, CImplEntry(..), CImplBody(..), CClause(..),
  DeclFacts, entryParts, entryIface, entryKey, entryMethod, leadingDictParams,
  LinkedInstance(..)
}
import frontend.ast.{Pat(..), noDeclLoc}
import support.symbol_encoding.{encodePair}
import array as A
import map as M
import support.ordmap.{OrdMap, omHasKey, omFromNames, omKeys, omEmpty}
import list.{reverse, zip}
import string.{startsWith}

public export data ImplFrame = ImplFrame {
  target : Int,
  owner : String,
  entry : CImplEntry,
  patterns : List Pat,
  arity : Int,
  leading : Int,
}

fault : String -> String -> Result EmitFault a
fault owner reason = Err (EmitFault owner reason)

reserveGroup : EmitState ->
  Array CImplEntry ->
  ImplClauseGroup ->
  Result EmitFault ImplFrame
reserveGroup state entries group = start ()
  where
    start () = match group.indices
      [] => fault group.method "empty implementation group"
      first :: _ => do
        clauses <- collect group.indices []
        frame <- match layoutFunction noDeclLoc clauses
          Err faults => fault group.method (display faults)
          Ok frame => Ok frame
        let owner = "<impl:" ++ encodePair group.key group.method ++ ">"
        target <- reserveFrame state owner frame
        let entry = entries[first]
        let (patterns, _) = entryParts entry
        Ok
          (ImplFrame
            target
            owner
            entry
            patterns
            (length patterns)
            (leadingDictParams patterns))
    collect [] acc = Ok (reverse acc)
    collect (index :: rest) acc =
      if index < 0 || index >= length entries then
        fault group.method "implementation index is outside Core entries"
      else
        let entry = entries[index]
        let (patterns, body) = entryParts entry
        if entryKey entry /= group.key || entryMethod entry /= group.method then
          fault group.method "implementation group identity disagrees with Core"
        else
          collect rest (CClause patterns body :: acc)

-- The array is indexed by `EmitPlan.implGroups` position. A group of an
-- imported instance gets no frame: its slot (and the inherited defaults it
-- owns) is native, so its position holds None.
export
reserveImplFrames : EmitState ->
  OrdMap Unit ->
  List CImplEntry ->
  EmitPlan ->
  Result EmitFault (Array (Option ImplFrame))
reserveImplFrames state imported entries plan = go plan.implGroups []
  where
    indexed = A.fromList entries
    go [] acc = Ok (A.fromList (reverse acc))
    go (group :: rest) acc =
      if omHasKey group.key imported then
        go rest (None :: acc)
      else do
        info <- reserveGroup state indexed group
        go rest (Some info :: acc)

-- The names of the impl and slot frames the object holds for the instance
-- `key`.
export
instanceFrames : String -> BytecodeObject -> List String
instanceFrames key object =
  let part = encodePair key ""
  filter
    (name =>
      startsWith ("<impl:" ++ part) name || startsWith ("<slot:" ++ part) name)
    (map (code => (code : FunctionCode).name) object.functions)

-- How many impl and slot frames the object holds for instances the modules
-- `libs` own; a bytecode half that imports its library's instances holds none.
export
libraryImplFrames : List String -> CProgram -> BytecodeObject -> Int
libraryImplFrames libs (CProgram _ _ _ impls _ facts) object =
  let owners = omFromNames libs omEmpty
  let owned =
    filter
      (key => match implOwner facts key
        Some owner => omHasKey owner owners
        None => False)
      (omKeys (omFromNames (map entryKey impls) omEmpty))
  sum (map (key => length (instanceFrames key object)) owned)

inherited : CImplEntry -> Bool
inherited (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ _)) = True
inherited _ = False

loads : Int -> Int -> List AsmItem
loads start count =
  map (index => Emit 1 [Immediate index]) [start..start + count]

receiver : EmitState -> ImplFrame -> Int -> Int -> Int -> Result EmitFault Unit
receiver state info contexts supers slots = start ()
  where
    start () = match getAt contexts info.patterns
      Some (PVar name _ _) =>
        Ok
          (state.receivers :=
            M.insert info.owner (name, supers, slots) !state.receivers)
      _ => fault info.owner "default receiver is not a dictionary parameter"
    getAt _ [] = None
    getAt 0 (x :: _) = Some x
    getAt n (_ :: rest) = getAt (n - 1) rest

slotWrapper : EmitState ->
  Array (Option ImplFrame) ->
  String ->
  String ->
  Int ->
  Int ->
  Int ->
  MethodSlot ->
  SlotCallee ->
  Result EmitFault Int
slotWrapper state groups key iface supers requirements slots slot callee =
  if callee.group < 0 || callee.group >= length groups then
    fault key "method slot has no implementation group"
  else match groups[callee.group]
    None => fault key "method slot names an imported implementation group"
    Some info =>
      slotFrame state key iface supers requirements slots slot callee info

slotFrame : EmitState ->
  String ->
  String ->
  Int ->
  Int ->
  Int ->
  MethodSlot ->
  SlotCallee ->
  ImplFrame ->
  Result EmitFault Int
slotFrame state key iface supers requirements slots slot callee info =
  let cells = if callee.inherited then 1 else info.leading - slot.contextDicts
  let values = info.arity - slot.contextDicts - cells
  if entryKey info.entry /= key
    || entryIface info.entry /= iface
    || entryMethod info.entry /= slot.method
    || inherited info.entry /= callee.inherited then
    fault key "method slot disagrees with implementation identity"
  else if cells < 0
    || values < 0
    || slot.contextDicts > info.leading
    || callee.inherited && info.leading < slot.contextDicts + 1
    || not callee.inherited && cells > requirements then
    fault key "method implementation has an incompatible dictionary prefix"
  else do
    if callee.inherited then
      receiver state info slot.contextDicts supers slots
    else if M.has (key, slot.method) !state.staticMethods then
      fault key "duplicate static method implementation"
    else
      Ok
        (state.staticMethods :=
          M.insert
            (key, slot.method)
            (StaticMethod
              iface
              slot.valueArity
              info.target
              slot.contextDicts
              cells
              info.arity)
            !state.staticMethods)
    let arity = 1 + slot.contextDicts + values
    let cellLoads =
      if callee.inherited then
        loads 0 1
      else
        flatMap
          (index => [Emit 1 [Immediate 0], Emit 16 [Immediate index]])
          [supers + slots..supers + slots + cells]
    let code =
      loads 1 slot.contextDicts
        ++ cellLoads
        ++ loads (1 + slot.contextDicts) values
        ++ [Emit 33 [Immediate info.target, Immediate info.arity]]
    assembled <- match assemble code []
      Err error => fault key (display error)
      Ok result => Ok result
    let index = !state.nextFunction
    let _ = state.nextFunction := index + 1
    let _ =
      state.functions :=
        M.insert
          index
          (FunctionCode
            ("<slot:" ++ encodePair key slot.method ++ ">")
            arity
            arity
            0
            assembled.code)
          !state.functions
    Ok (reference state (BytecodeFunction index))

reserveSlots : EmitState ->
  String ->
  Int ->
  List MethodSlot ->
  Result EmitFault Unit
reserveSlots state iface supers slots = go 0 slots
  where
    go _ [] = Ok ()
    go index (slot :: rest) =
      if slot.contextDicts < 0 then
        fault iface "negative method context count"
      else
        state.methods :=
          M.insert
            (iface, slot.method)
            (MethodLayout (supers + index) slot.contextDicts)
            !state.methods
        go (index + 1) rest

fillSlots : EmitState ->
  Array (Option ImplFrame) ->
  String ->
  String ->
  Int ->
  Int ->
  List MethodSlot ->
  List (List SlotCallee) ->
  Result EmitFault (List Int)
fillSlots state groups key iface supers requirements slots fills = start ()
  where
    start () =
      if length slots /= length fills then
        fault key "method table slot count mismatch"
      else
        go (zip slots fills) []
    count = length slots
    go [] acc = Ok (reverse acc)
    go ((slot, [callee]) :: rest) acc = do
      index <- slotWrapper
        state
        groups
        key
        iface
        supers
        requirements
        count
        slot
        callee
      go rest (index :: acc)
    go _ _ = fault key "method slot does not have one implementation"

-- An imported instance becomes a dictionary reference: the linker supplies the
-- native slot words, so no slot wrapper or template is built here.  A linked
-- library's instance (`DeclFacts.factLinked`) has no impl entry in the program,
-- so the plan has no table for it: its row gives the dictionary's counts.
export
reserveDictionaryTables : EmitState ->
  OrdMap Unit ->
  DeclFacts ->
  EmitPlan ->
  Array (Option ImplFrame) ->
  Result EmitFault Unit
reserveDictionaryTables state imported facts plan groups = start ()
  where
    start () = do
      slots (M.entries plan.methodTables.slots)
      instances (M.entries plan.methodTables.instances)
      linkedInstances facts.factLinked.linkedInstances
    linkedInstances [] = Ok ()
    linkedInstances (row :: rest) =
      if M.has (row : LinkedInstance).liKey plan.methodTables.instances then
        linkedInstances rest
      else match M.get row.liIface plan.methodTables.slots
        Some methods if length methods /= row.liSlots =>
          fault
            row.liKey
            "linked instance slot count disagrees with its interface's slots"
        _ =>
          let index =
            reference
              state
              (DictionaryReference
                row.liIface
                row.liKey
                row.liSupers
                row.liRequires
                row.liSlots)
          state.dictionaries :=
            M.insert
              row.liKey
              (DictionaryLayout index row.liSupers row.liRequires True)
              !state.dictionaries
          linkedInstances rest
    superCounts =
      fold
        (table (key, count) => M.insert key count table)
        empty
        facts.factSupers
    requireCounts =
      fold
        (table (key, count) => M.insert key count table)
        empty
        facts.factRequires
    count table key = optionOr 0 (M.get key table)
    slots [] = Ok ()
    slots ((iface, methods) :: rest) = do
      reserveSlots state iface (count superCounts iface) methods
      slots rest
    instances [] = Ok ()
    instances ((key, table) :: rest) = do
      let iface = (table : InstanceTable).iface
      let supers = count superCounts iface
      let requirements = count requireCounts key
      let methods = optionOr [] (M.get iface plan.methodTables.slots)
      index <- if omHasKey key imported then
        Ok
          (reference
            state
            (DictionaryReference
              iface
              key
              supers
              requirements
              (length methods)))
      else do
        filled <- fillSlots
          state
          groups
          key
          iface
          supers
          requirements
          methods
          table.fills
        Ok
          (reference
            state
            (DictionaryTemplate iface key filled supers requirements))
      let _ =
        state.dictionaries :=
          M.insert
            key
            (DictionaryLayout index supers requirements (omHasKey key imported))
            !state.dictionaries
      instances rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "layoutFunction" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "Reference" true) (mem "FunctionCode" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true) (mem "assemble" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "MethodSlot" false) (mem "SlotCallee" false) (mem "InstanceTable" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "implOwner" false) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CClause" true) (mem "DeclFacts" false) (mem "entryParts" false) (mem "entryIface" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "leadingDictParams" false) (mem "LinkedInstance" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DData Public "ImplFrame" () ((variant "ImplFrame" (ConNamed (field "target" (TyCon "Int")) (field "owner" (TyCon "String")) (field "entry" (TyCon "CImplEntry")) (field "patterns" (TyApp (TyCon "List") (TyCon "Pat"))) (field "arity" (TyCon "Int")) (field "leading" (TyCon "Int"))))) ())
(DTypeSig false "fault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyVar "a")))))
(DFunDef false "fault" ((PVar "owner") (PVar "reason")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "owner")) (EVar "reason"))))
(DTypeSig false "reserveGroup" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "Array") (TyCon "CImplEntry")) (TyFun (TyCon "ImplClauseGroup") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "ImplFrame"))))))
(DFunDef false "reserveGroup" ((PVar "state") (PVar "entries") (PVar "group")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EMatch (EFieldAccess (EVar "group") "indices") (arm (PList) () (EApp (EApp (EVar "fault") (EFieldAccess (EVar "group") "method")) (ELit (LString "empty implementation group")))) (arm (PCons (PVar "first") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "collect") (EFieldAccess (EVar "group") "indices")) (EListLit))) (ELam ((PVar "clauses")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "layoutFunction") (EVar "noDeclLoc")) (EVar "clauses")) (arm (PCon "Err" (PVar "faults")) () (EApp (EApp (EVar "fault") (EFieldAccess (EVar "group") "method")) (EApp (EVar "display") (EVar "faults")))) (arm (PCon "Ok" (PVar "frame")) () (EApp (EVar "Ok") (EVar "frame"))))) (ELam ((PVar "frame")) (ELet false (PVar "owner") (EBinOp "++" (EBinOp "++" (ELit (LString "<impl:")) (EApp (EApp (EVar "encodePair") (EFieldAccess (EVar "group") "key")) (EFieldAccess (EVar "group") "method"))) (ELit (LString ">"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveFrame") (EVar "state")) (EVar "owner")) (EVar "frame"))) (ELam ((PVar "target")) (ELet false (PVar "entry") (EApp (EApp (EVar "$core.index") (EVar "entries")) (EVar "first")) (ELet false (PTuple (PVar "patterns") PWild) (EApp (EVar "entryParts") (EVar "entry")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplFrame") (EVar "target")) (EVar "owner")) (EVar "entry")) (EVar "patterns")) (EApp (EVar "length") (EVar "patterns"))) (EApp (EVar "leadingDictParams") (EVar "patterns"))))))))))))))))) (lgb "collect" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc")))) (clause ((PCons (PVar "index") (PVar "rest")) (PVar "acc")) (EIf (EBinOp "||" (EBinOp "<" (EVar "index") (ELit (LInt 0))) (EBinOp ">=" (EVar "index") (EApp (EVar "length") (EVar "entries")))) (EApp (EApp (EVar "fault") (EFieldAccess (EVar "group") "method")) (ELit (LString "implementation index is outside Core entries"))) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EVar "$core.index") (EVar "entries")) (EVar "index"))) (DoLet false false (PTuple (PVar "patterns") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "entryKey") (EVar "entry")) (EFieldAccess (EVar "group") "key")) (EBinOp "/=" (EApp (EVar "entryMethod") (EVar "entry")) (EFieldAccess (EVar "group") "method"))) (EApp (EApp (EVar "fault") (EFieldAccess (EVar "group") "method")) (ELit (LString "implementation group identity disagrees with Core"))) (EApp (EApp (EVar "collect") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "CClause") (EVar "patterns")) (EVar "body")) (EVar "acc")))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "reserveImplFrames" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ImplFrame")))))))))
(DFunDef false "reserveImplFrames" ((PVar "state") (PVar "imported") (PVar "entries") (PVar "plan")) (ELetGroup ((lgb "indexed" (clause () (EApp (EVar "A.fromList") (EVar "entries")))) (lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "A.fromList") (EApp (EVar "reverse") (EVar "acc"))))) (clause ((PCons (PVar "group") (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "group") "key")) (EVar "imported")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "None") (EVar "acc"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveGroup") (EVar "state")) (EVar "indexed")) (EVar "group"))) (ELam ((PVar "info")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EApp (EVar "Some") (EVar "info")) (EVar "acc"))))))))) (EApp (EApp (EVar "go") (EFieldAccess (EVar "plan") "implGroups")) (EListLit))))
(DTypeSig true "instanceFrames" (TyFun (TyCon "String") (TyFun (TyCon "BytecodeObject") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "instanceFrames" ((PVar "key") (PVar "object")) (EBlock (DoLet false false (PVar "part") (EApp (EApp (EVar "encodePair") (EVar "key")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (ELit (LString "<impl:")) (EVar "part"))) (EVar "name")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (ELit (LString "<slot:")) (EVar "part"))) (EVar "name"))))) (EApp (EApp (EVar "map") (ELam ((PVar "code")) (EFieldAccess (EAnnot (EVar "code") (TyCon "FunctionCode")) "name"))) (EFieldAccess (EVar "object") "functions"))))))
(DTypeSig true "libraryImplFrames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyFun (TyCon "BytecodeObject") (TyCon "Int")))))
(DFunDef false "libraryImplFrames" ((PVar "libs") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts")) (PVar "object")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoLet false false (PVar "owned") (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "owners"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoExpr (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "key")) (EApp (EVar "length") (EApp (EApp (EVar "instanceFrames") (EVar "key")) (EVar "object"))))) (EVar "owned"))))))
(DTypeSig false "inherited" (TyFun (TyCon "CImplEntry") (TyCon "Bool")))
(DFunDef false "inherited" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "inherited" (PWild) (EVar "False"))
(DTypeSig false "loads" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "AsmItem")))))
(DFunDef false "loads" ((PVar "start") (PVar "count")) (EApp (EApp (EVar "map") (ELam ((PVar "index")) (EApp (EApp (EVar "Emit") (ELit (LInt 1))) (EListLit (EApp (EVar "Immediate") (EVar "index")))))) (ERangeList (EVar "start") (EBinOp "+" (EVar "start") (EVar "count")) false)))
(DTypeSig false "receiver" (TyFun (TyCon "EmitState") (TyFun (TyCon "ImplFrame") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "receiver" ((PVar "state") (PVar "info") (PVar "contexts") (PVar "supers") (PVar "slots")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EMatch (EApp (EApp (EVar "getAt") (EVar "contexts")) (EFieldAccess (EVar "info") "patterns")) (arm (PCon "Some" (PCon "PVar" (PVar "name") PWild PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "receivers")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "info") "owner")) (ETuple (EVar "name") (EVar "supers") (EVar "slots"))) (EUnOp "!" (EFieldAccess (EVar "state") "receivers")))))) (arm PWild () (EApp (EApp (EVar "fault") (EFieldAccess (EVar "info") "owner")) (ELit (LString "default receiver is not a dictionary parameter"))))))) (lgb "getAt" (clause (PWild (PList)) (EVar "None")) (clause ((PLit (LInt 0)) (PCons (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x"))) (clause ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "getAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig false "slotWrapper" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ImplFrame"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))))))))
(DFunDef false "slotWrapper" ((PVar "state") (PVar "groups") (PVar "key") (PVar "iface") (PVar "supers") (PVar "requirements") (PVar "slots") (PVar "slot") (PVar "callee")) (EIf (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "callee") "group") (ELit (LInt 0))) (EBinOp ">=" (EFieldAccess (EVar "callee") "group") (EApp (EVar "length") (EVar "groups")))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method slot has no implementation group"))) (EMatch (EApp (EApp (EVar "$core.index") (EVar "groups")) (EFieldAccess (EVar "callee") "group")) (arm (PCon "None") () (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method slot names an imported implementation group")))) (arm (PCon "Some" (PVar "info")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotFrame") (EVar "state")) (EVar "key")) (EVar "iface")) (EVar "supers")) (EVar "requirements")) (EVar "slots")) (EVar "slot")) (EVar "callee")) (EVar "info"))))))
(DTypeSig false "slotFrame" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))))))))
(DFunDef false "slotFrame" ((PVar "state") (PVar "key") (PVar "iface") (PVar "supers") (PVar "requirements") (PVar "slots") (PVar "slot") (PVar "callee") (PVar "info")) (EBlock (DoLet false false (PVar "cells") (EIf (EFieldAccess (EVar "callee") "inherited") (ELit (LInt 1)) (EBinOp "-" (EFieldAccess (EVar "info") "leading") (EFieldAccess (EVar "slot") "contextDicts")))) (DoLet false false (PVar "values") (EBinOp "-" (EBinOp "-" (EFieldAccess (EVar "info") "arity") (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cells"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "entryKey") (EFieldAccess (EVar "info") "entry")) (EVar "key")) (EBinOp "/=" (EApp (EVar "entryIface") (EFieldAccess (EVar "info") "entry")) (EVar "iface"))) (EBinOp "/=" (EApp (EVar "entryMethod") (EFieldAccess (EVar "info") "entry")) (EFieldAccess (EVar "slot") "method"))) (EBinOp "/=" (EApp (EVar "inherited") (EFieldAccess (EVar "info") "entry")) (EFieldAccess (EVar "callee") "inherited"))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method slot disagrees with implementation identity"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "cells") (ELit (LInt 0))) (EBinOp "<" (EVar "values") (ELit (LInt 0)))) (EBinOp ">" (EFieldAccess (EVar "slot") "contextDicts") (EFieldAccess (EVar "info") "leading"))) (EBinOp "&&" (EFieldAccess (EVar "callee") "inherited") (EBinOp "<" (EFieldAccess (EVar "info") "leading") (EBinOp "+" (EFieldAccess (EVar "slot") "contextDicts") (ELit (LInt 1)))))) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "callee") "inherited")) (EBinOp ">" (EVar "cells") (EVar "requirements")))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method implementation has an incompatible dictionary prefix"))) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "callee") "inherited") (EApp (EApp (EApp (EApp (EApp (EVar "receiver") (EVar "state")) (EVar "info")) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "supers")) (EVar "slots")) (EIf (EApp (EApp (EVar "M.has") (ETuple (EVar "key") (EFieldAccess (EVar "slot") "method"))) (EUnOp "!" (EFieldAccess (EVar "state") "staticMethods"))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "duplicate static method implementation"))) (EApp (EVar "Ok") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "staticMethods")) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "key") (EFieldAccess (EVar "slot") "method"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "StaticMethod") (EVar "iface")) (EFieldAccess (EVar "slot") "valueArity")) (EFieldAccess (EVar "info") "target")) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cells")) (EFieldAccess (EVar "info") "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "staticMethods")))))))) (ELam (PWild) (ELet false (PVar "arity") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "values")) (ELet false (PVar "cellLoads") (EIf (EFieldAccess (EVar "callee") "inherited") (EApp (EApp (EVar "loads") (ELit (LInt 0))) (ELit (LInt 1))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "index")) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 1))) (EListLit (EApp (EVar "Immediate") (ELit (LInt 0))))) (EApp (EApp (EVar "Emit") (ELit (LInt 16))) (EListLit (EApp (EVar "Immediate") (EVar "index"))))))) (ERangeList (EBinOp "+" (EVar "supers") (EVar "slots")) (EBinOp "+" (EBinOp "+" (EVar "supers") (EVar "slots")) (EVar "cells")) false))) (ELet false (PVar "code") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "loads") (ELit (LInt 1))) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cellLoads")) (EApp (EApp (EVar "loads") (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts"))) (EVar "values"))) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 33))) (EListLit (EApp (EVar "Immediate") (EFieldAccess (EVar "info") "target")) (EApp (EVar "Immediate") (EFieldAccess (EVar "info") "arity")))))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EVar "code")) (EListLit)) (arm (PCon "Err" (PVar "error")) () (EApp (EApp (EVar "fault") (EVar "key")) (EApp (EVar "display") (EVar "error")))) (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))))) (ELam ((PVar "assembled")) (ELet false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.insert") (EVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EBinOp "++" (EBinOp "++" (ELit (LString "<slot:")) (EApp (EApp (EVar "encodePair") (EVar "key")) (EFieldAccess (EVar "slot") "method"))) (ELit (LString ">")))) (EVar "arity")) (EVar "arity")) (ELit (LInt 0))) (EFieldAccess (EVar "assembled") "code"))) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (EApp (EVar "Ok") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "BytecodeFunction") (EVar "index")))))))))))))))))))
(DTypeSig false "reserveSlots" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "reserveSlots" ((PVar "state") (PVar "iface") (PVar "supers") (PVar "slots")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "index") (PCons (PVar "slot") (PVar "rest"))) (EIf (EBinOp "<" (EFieldAccess (EVar "slot") "contextDicts") (ELit (LInt 0))) (EApp (EApp (EVar "fault") (EVar "iface")) (ELit (LString "negative method context count"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "methods")) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "iface") (EFieldAccess (EVar "slot") "method"))) (EApp (EApp (EVar "MethodLayout") (EBinOp "+" (EVar "supers") (EVar "index"))) (EFieldAccess (EVar "slot") "contextDicts"))) (EUnOp "!" (EFieldAccess (EVar "state") "methods"))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "slots"))))
(DTypeSig false "fillSlots" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ImplFrame"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "SlotCallee"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "Int"))))))))))))
(DFunDef false "fillSlots" ((PVar "state") (PVar "groups") (PVar "key") (PVar "iface") (PVar "supers") (PVar "requirements") (PVar "slots") (PVar "fills")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "slots")) (EApp (EVar "length") (EVar "fills"))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method table slot count mismatch"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "zip") (EVar "slots")) (EVar "fills"))) (EListLit))))) (lgb "count" (clause () (EApp (EVar "length") (EVar "slots")))) (lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc")))) (clause ((PCons (PTuple (PVar "slot") (PList (PVar "callee"))) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotWrapper") (EVar "state")) (EVar "groups")) (EVar "key")) (EVar "iface")) (EVar "supers")) (EVar "requirements")) (EVar "count")) (EVar "slot")) (EVar "callee"))) (ELam ((PVar "index")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "index") (EVar "acc")))))) (clause (PWild PWild) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method slot does not have one implementation")))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "reserveDictionaryTables" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ImplFrame"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "reserveDictionaryTables" ((PVar "state") (PVar "imported") (PVar "facts") (PVar "plan") (PVar "groups")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "slots") (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "slots")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "instances") (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "instances")))) (ELam (PWild) (EApp (EVar "linkedInstances") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedInstances")))))))) (lgb "linkedInstances" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "row") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EFieldAccess (EAnnot (EVar "row") (TyCon "LinkedInstance")) "liKey")) (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "instances")) (EApp (EVar "linkedInstances") (EVar "rest")) (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "row") "liIface")) (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "slots")) (arm (PCon "Some" (PVar "methods")) ((GBool (EBinOp "/=" (EApp (EVar "length") (EVar "methods")) (EFieldAccess (EVar "row") "liSlots")))) (EApp (EApp (EVar "fault") (EFieldAccess (EVar "row") "liKey")) (ELit (LString "linked instance slot count disagrees with its interface's slots")))) (arm PWild () (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryReference") (EFieldAccess (EVar "row") "liIface")) (EFieldAccess (EVar "row") "liKey")) (EFieldAccess (EVar "row") "liSupers")) (EFieldAccess (EVar "row") "liRequires")) (EFieldAccess (EVar "row") "liSlots")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "dictionaries")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "row") "liKey")) (EApp (EApp (EApp (EApp (EVar "DictionaryLayout") (EVar "index")) (EFieldAccess (EVar "row") "liSupers")) (EFieldAccess (EVar "row") "liRequires")) (EVar "True"))) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))))) (DoExpr (EApp (EVar "linkedInstances") (EVar "rest"))))))))) (lgb "superCounts" (clause () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PTuple (PVar "key") (PVar "count"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "count")) (EVar "table")))) (EVar "empty")) (EFieldAccess (EVar "facts") "factSupers")))) (lgb "requireCounts" (clause () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PTuple (PVar "key") (PVar "count"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "count")) (EVar "table")))) (EVar "empty")) (EFieldAccess (EVar "facts") "factRequires")))) (lgb "count" (clause ((PVar "table") (PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "table"))))) (lgb "slots" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple (PVar "iface") (PVar "methods")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "reserveSlots") (EVar "state")) (EVar "iface")) (EApp (EApp (EVar "count") (EVar "superCounts")) (EVar "iface"))) (EVar "methods"))) (ELam (PWild) (EApp (EVar "slots") (EVar "rest")))))) (lgb "instances" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple (PVar "key") (PVar "table")) (PVar "rest"))) (ELet false (PVar "iface") (EFieldAccess (EAnnot (EVar "table") (TyCon "InstanceTable")) "iface") (ELet false (PVar "supers") (EApp (EApp (EVar "count") (EVar "superCounts")) (EVar "iface")) (ELet false (PVar "requirements") (EApp (EApp (EVar "count") (EVar "requireCounts")) (EVar "key")) (ELet false (PVar "methods") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "iface")) (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "slots"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "imported")) (EApp (EVar "Ok") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryReference") (EVar "iface")) (EVar "key")) (EVar "supers")) (EVar "requirements")) (EApp (EVar "length") (EVar "methods"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fillSlots") (EVar "state")) (EVar "groups")) (EVar "key")) (EVar "iface")) (EVar "supers")) (EVar "requirements")) (EVar "methods")) (EFieldAccess (EVar "table") "fills"))) (ELam ((PVar "filled")) (EApp (EVar "Ok") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryTemplate") (EVar "iface")) (EVar "key")) (EVar "filled")) (EVar "supers")) (EVar "requirements")))))))) (ELam ((PVar "index")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "dictionaries")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "DictionaryLayout") (EVar "index")) (EVar "supers")) (EVar "requirements")) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "imported")))) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries")))) (EApp (EVar "instances") (EVar "rest")))))))))))) (EApp (EVar "start") (ELit LUnit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "layoutFunction" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "Reference" true) (mem "FunctionCode" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true) (mem "assemble" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "MethodSlot" false) (mem "SlotCallee" false) (mem "InstanceTable" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "implOwner" false) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CClause" true) (mem "DeclFacts" false) (mem "entryParts" false) (mem "entryIface" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "leadingDictParams" false) (mem "LinkedInstance" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omKeys" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DData Public "ImplFrame" () ((variant "ImplFrame" (ConNamed (field "target" (TyCon "Int")) (field "owner" (TyCon "String")) (field "entry" (TyCon "CImplEntry")) (field "patterns" (TyApp (TyCon "List") (TyCon "Pat"))) (field "arity" (TyCon "Int")) (field "leading" (TyCon "Int"))))) ())
(DTypeSig false "fault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyVar "a")))))
(DFunDef false "fault" ((PVar "owner") (PVar "reason")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "owner")) (EVar "reason"))))
(DTypeSig false "reserveGroup" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "Array") (TyCon "CImplEntry")) (TyFun (TyCon "ImplClauseGroup") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "ImplFrame"))))))
(DFunDef false "reserveGroup" ((PVar "state") (PVar "entries") (PVar "group")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EMatch (EFieldAccess (EVar "group") "indices") (arm (PList) () (EApp (EApp (EVar "fault") (EFieldAccess (EVar "group") "method")) (ELit (LString "empty implementation group")))) (arm (PCons (PVar "first") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "collect") (EFieldAccess (EVar "group") "indices")) (EListLit))) (ELam ((PVar "clauses")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "layoutFunction") (EVar "noDeclLoc")) (EVar "clauses")) (arm (PCon "Err" (PVar "faults")) () (EApp (EApp (EVar "fault") (EFieldAccess (EVar "group") "method")) (EApp (EMethodRef "display") (EVar "faults")))) (arm (PCon "Ok" (PVar "frame")) () (EApp (EVar "Ok") (EVar "frame"))))) (ELam ((PVar "frame")) (ELet false (PVar "owner") (EBinOp "++" (EBinOp "++" (ELit (LString "<impl:")) (EApp (EApp (EVar "encodePair") (EFieldAccess (EVar "group") "key")) (EFieldAccess (EVar "group") "method"))) (ELit (LString ">"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveFrame") (EVar "state")) (EVar "owner")) (EVar "frame"))) (ELam ((PVar "target")) (ELet false (PVar "entry") (EApp (EApp (EVar "$core.index") (EVar "entries")) (EVar "first")) (ELet false (PTuple (PVar "patterns") PWild) (EApp (EVar "entryParts") (EVar "entry")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplFrame") (EVar "target")) (EVar "owner")) (EVar "entry")) (EVar "patterns")) (EApp (EMethodRef "length") (EVar "patterns"))) (EApp (EVar "leadingDictParams") (EVar "patterns"))))))))))))))))) (lgb "collect" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc")))) (clause ((PCons (PVar "index") (PVar "rest")) (PVar "acc")) (EIf (EBinOp "||" (EBinOp "<" (EMethodRef "index") (ELit (LInt 0))) (EBinOp ">=" (EMethodRef "index") (EApp (EMethodRef "length") (EVar "entries")))) (EApp (EApp (EVar "fault") (EFieldAccess (EVar "group") "method")) (ELit (LString "implementation index is outside Core entries"))) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EVar "$core.index") (EVar "entries")) (EMethodRef "index"))) (DoLet false false (PTuple (PVar "patterns") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "entryKey") (EVar "entry")) (EFieldAccess (EVar "group") "key")) (EBinOp "/=" (EApp (EVar "entryMethod") (EVar "entry")) (EFieldAccess (EVar "group") "method"))) (EApp (EApp (EVar "fault") (EFieldAccess (EVar "group") "method")) (ELit (LString "implementation group identity disagrees with Core"))) (EApp (EApp (EVar "collect") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "CClause") (EVar "patterns")) (EVar "body")) (EVar "acc")))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "reserveImplFrames" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "EmitPlan") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ImplFrame")))))))))
(DFunDef false "reserveImplFrames" ((PVar "state") (PVar "imported") (PVar "entries") (PVar "plan")) (ELetGroup ((lgb "indexed" (clause () (EApp (EVar "A.fromList") (EVar "entries")))) (lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "A.fromList") (EApp (EVar "reverse") (EVar "acc"))))) (clause ((PCons (PVar "group") (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "group") "key")) (EVar "imported")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "None") (EVar "acc"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveGroup") (EVar "state")) (EVar "indexed")) (EVar "group"))) (ELam ((PVar "info")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EApp (EVar "Some") (EVar "info")) (EVar "acc"))))))))) (EApp (EApp (EVar "go") (EFieldAccess (EVar "plan") "implGroups")) (EListLit))))
(DTypeSig true "instanceFrames" (TyFun (TyCon "String") (TyFun (TyCon "BytecodeObject") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "instanceFrames" ((PVar "key") (PVar "object")) (EBlock (DoLet false false (PVar "part") (EApp (EApp (EVar "encodePair") (EVar "key")) (ELit (LString "")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (ELit (LString "<impl:")) (EVar "part"))) (EVar "name")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (ELit (LString "<slot:")) (EVar "part"))) (EVar "name"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "code")) (EFieldAccess (EAnnot (EVar "code") (TyCon "FunctionCode")) "name"))) (EFieldAccess (EVar "object") "functions"))))))
(DTypeSig true "libraryImplFrames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyFun (TyCon "BytecodeObject") (TyCon "Int")))))
(DFunDef false "libraryImplFrames" ((PVar "libs") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts")) (PVar "object")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromNames") (EVar "libs")) (EVar "omEmpty"))) (DoLet false false (PVar "owned") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "owners"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoExpr (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (EApp (EMethodRef "length") (EApp (EApp (EVar "instanceFrames") (EVar "key")) (EVar "object"))))) (EVar "owned"))))))
(DTypeSig false "inherited" (TyFun (TyCon "CImplEntry") (TyCon "Bool")))
(DFunDef false "inherited" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "inherited" (PWild) (EVar "False"))
(DTypeSig false "loads" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "AsmItem")))))
(DFunDef false "loads" ((PVar "start") (PVar "count")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "index")) (EApp (EApp (EVar "Emit") (ELit (LInt 1))) (EListLit (EApp (EVar "Immediate") (EMethodRef "index")))))) (ERangeList (EVar "start") (EBinOp "+" (EVar "start") (EDictApp "count")) false)))
(DTypeSig false "receiver" (TyFun (TyCon "EmitState") (TyFun (TyCon "ImplFrame") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "receiver" ((PVar "state") (PVar "info") (PVar "contexts") (PVar "supers") (PVar "slots")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EMatch (EApp (EApp (EVar "getAt") (EVar "contexts")) (EFieldAccess (EVar "info") "patterns")) (arm (PCon "Some" (PCon "PVar" (PVar "name") PWild PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "receivers")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "info") "owner")) (ETuple (EVar "name") (EVar "supers") (EVar "slots"))) (EUnOp "!" (EFieldAccess (EVar "state") "receivers")))))) (arm PWild () (EApp (EApp (EVar "fault") (EFieldAccess (EVar "info") "owner")) (ELit (LString "default receiver is not a dictionary parameter"))))))) (lgb "getAt" (clause (PWild (PList)) (EVar "None")) (clause ((PLit (LInt 0)) (PCons (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x"))) (clause ((PVar "n") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "getAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig false "slotWrapper" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ImplFrame"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))))))))
(DFunDef false "slotWrapper" ((PVar "state") (PVar "groups") (PVar "key") (PVar "iface") (PVar "supers") (PVar "requirements") (PVar "slots") (PVar "slot") (PVar "callee")) (EIf (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "callee") "group") (ELit (LInt 0))) (EBinOp ">=" (EFieldAccess (EVar "callee") "group") (EApp (EMethodRef "length") (EVar "groups")))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method slot has no implementation group"))) (EMatch (EApp (EApp (EVar "$core.index") (EVar "groups")) (EFieldAccess (EVar "callee") "group")) (arm (PCon "None") () (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method slot names an imported implementation group")))) (arm (PCon "Some" (PVar "info")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotFrame") (EVar "state")) (EVar "key")) (EVar "iface")) (EVar "supers")) (EVar "requirements")) (EVar "slots")) (EVar "slot")) (EVar "callee")) (EVar "info"))))))
(DTypeSig false "slotFrame" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))))))))
(DFunDef false "slotFrame" ((PVar "state") (PVar "key") (PVar "iface") (PVar "supers") (PVar "requirements") (PVar "slots") (PVar "slot") (PVar "callee") (PVar "info")) (EBlock (DoLet false false (PVar "cells") (EIf (EFieldAccess (EVar "callee") "inherited") (ELit (LInt 1)) (EBinOp "-" (EFieldAccess (EVar "info") "leading") (EFieldAccess (EVar "slot") "contextDicts")))) (DoLet false false (PVar "values") (EBinOp "-" (EBinOp "-" (EFieldAccess (EVar "info") "arity") (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cells"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "entryKey") (EFieldAccess (EVar "info") "entry")) (EVar "key")) (EBinOp "/=" (EApp (EVar "entryIface") (EFieldAccess (EVar "info") "entry")) (EVar "iface"))) (EBinOp "/=" (EApp (EVar "entryMethod") (EFieldAccess (EVar "info") "entry")) (EFieldAccess (EVar "slot") "method"))) (EBinOp "/=" (EApp (EVar "inherited") (EFieldAccess (EVar "info") "entry")) (EFieldAccess (EVar "callee") "inherited"))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method slot disagrees with implementation identity"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "cells") (ELit (LInt 0))) (EBinOp "<" (EVar "values") (ELit (LInt 0)))) (EBinOp ">" (EFieldAccess (EVar "slot") "contextDicts") (EFieldAccess (EVar "info") "leading"))) (EBinOp "&&" (EFieldAccess (EVar "callee") "inherited") (EBinOp "<" (EFieldAccess (EVar "info") "leading") (EBinOp "+" (EFieldAccess (EVar "slot") "contextDicts") (ELit (LInt 1)))))) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "callee") "inherited")) (EBinOp ">" (EVar "cells") (EVar "requirements")))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method implementation has an incompatible dictionary prefix"))) (EApp (EApp (EVar "$core.andThen") (EIf (EFieldAccess (EVar "callee") "inherited") (EApp (EApp (EApp (EApp (EApp (EVar "receiver") (EVar "state")) (EVar "info")) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "supers")) (EVar "slots")) (EIf (EApp (EApp (EVar "M.has") (ETuple (EVar "key") (EFieldAccess (EVar "slot") "method"))) (EUnOp "!" (EFieldAccess (EVar "state") "staticMethods"))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "duplicate static method implementation"))) (EApp (EVar "Ok") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "staticMethods")) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "key") (EFieldAccess (EVar "slot") "method"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "StaticMethod") (EVar "iface")) (EFieldAccess (EVar "slot") "valueArity")) (EFieldAccess (EVar "info") "target")) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cells")) (EFieldAccess (EVar "info") "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "staticMethods")))))))) (ELam (PWild) (ELet false (PVar "arity") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "values")) (ELet false (PVar "cellLoads") (EIf (EFieldAccess (EVar "callee") "inherited") (EApp (EApp (EVar "loads") (ELit (LInt 0))) (ELit (LInt 1))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "index")) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 1))) (EListLit (EApp (EVar "Immediate") (ELit (LInt 0))))) (EApp (EApp (EVar "Emit") (ELit (LInt 16))) (EListLit (EApp (EVar "Immediate") (EMethodRef "index"))))))) (ERangeList (EBinOp "+" (EVar "supers") (EVar "slots")) (EBinOp "+" (EBinOp "+" (EVar "supers") (EVar "slots")) (EVar "cells")) false))) (ELet false (PVar "code") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "loads") (ELit (LInt 1))) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cellLoads")) (EApp (EApp (EVar "loads") (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts"))) (EVar "values"))) (EListLit (EApp (EApp (EVar "Emit") (ELit (LInt 33))) (EListLit (EApp (EVar "Immediate") (EFieldAccess (EVar "info") "target")) (EApp (EVar "Immediate") (EFieldAccess (EVar "info") "arity")))))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EVar "code")) (EListLit)) (arm (PCon "Err" (PVar "error")) () (EApp (EApp (EVar "fault") (EVar "key")) (EApp (EMethodRef "display") (EVar "error")))) (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))))) (ELam ((PVar "assembled")) (ELet false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.insert") (EMethodRef "index")) (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EBinOp "++" (EBinOp "++" (ELit (LString "<slot:")) (EApp (EApp (EVar "encodePair") (EVar "key")) (EFieldAccess (EVar "slot") "method"))) (ELit (LString ">")))) (EVar "arity")) (EVar "arity")) (ELit (LInt 0))) (EFieldAccess (EVar "assembled") "code"))) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (EApp (EVar "Ok") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "BytecodeFunction") (EMethodRef "index")))))))))))))))))))
(DTypeSig false "reserveSlots" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "reserveSlots" ((PVar "state") (PVar "iface") (PVar "supers") (PVar "slots")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "index") (PCons (PVar "slot") (PVar "rest"))) (EIf (EBinOp "<" (EFieldAccess (EVar "slot") "contextDicts") (ELit (LInt 0))) (EApp (EApp (EVar "fault") (EVar "iface")) (ELit (LString "negative method context count"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "methods")) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "iface") (EFieldAccess (EVar "slot") "method"))) (EApp (EApp (EVar "MethodLayout") (EBinOp "+" (EVar "supers") (EMethodRef "index"))) (EFieldAccess (EVar "slot") "contextDicts"))) (EUnOp "!" (EFieldAccess (EVar "state") "methods"))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "slots"))))
(DTypeSig false "fillSlots" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ImplFrame"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "SlotCallee"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "Int"))))))))))))
(DFunDef false "fillSlots" ((PVar "state") (PVar "groups") (PVar "key") (PVar "iface") (PVar "supers") (PVar "requirements") (PVar "slots") (PVar "fills")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "slots")) (EApp (EMethodRef "length") (EVar "fills"))) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method table slot count mismatch"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "zip") (EVar "slots")) (EVar "fills"))) (EListLit))))) (lgb "count" (clause () (EApp (EMethodRef "length") (EVar "slots")))) (lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc")))) (clause ((PCons (PTuple (PVar "slot") (PList (PVar "callee"))) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotWrapper") (EVar "state")) (EVar "groups")) (EVar "key")) (EVar "iface")) (EVar "supers")) (EVar "requirements")) (EDictApp "count")) (EVar "slot")) (EVar "callee"))) (ELam ((PVar "index")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EMethodRef "index") (EVar "acc")))))) (clause (PWild PWild) (EApp (EApp (EVar "fault") (EVar "key")) (ELit (LString "method slot does not have one implementation")))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "reserveDictionaryTables" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ImplFrame"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "reserveDictionaryTables" ((PVar "state") (PVar "imported") (PVar "facts") (PVar "plan") (PVar "groups")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "slots") (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "slots")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "instances") (EApp (EVar "M.entries") (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "instances")))) (ELam (PWild) (EApp (EVar "linkedInstances") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedInstances")))))))) (lgb "linkedInstances" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "row") (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EFieldAccess (EAnnot (EVar "row") (TyCon "LinkedInstance")) "liKey")) (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "instances")) (EApp (EVar "linkedInstances") (EVar "rest")) (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "row") "liIface")) (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "slots")) (arm (PCon "Some" (PVar "methods")) ((GBool (EBinOp "/=" (EApp (EMethodRef "length") (EVar "methods")) (EFieldAccess (EVar "row") "liSlots")))) (EApp (EApp (EVar "fault") (EFieldAccess (EVar "row") "liKey")) (ELit (LString "linked instance slot count disagrees with its interface's slots")))) (arm PWild () (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryReference") (EFieldAccess (EVar "row") "liIface")) (EFieldAccess (EVar "row") "liKey")) (EFieldAccess (EVar "row") "liSupers")) (EFieldAccess (EVar "row") "liRequires")) (EFieldAccess (EVar "row") "liSlots")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "dictionaries")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "row") "liKey")) (EApp (EApp (EApp (EApp (EVar "DictionaryLayout") (EMethodRef "index")) (EFieldAccess (EVar "row") "liSupers")) (EFieldAccess (EVar "row") "liRequires")) (EVar "True"))) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))))) (DoExpr (EApp (EVar "linkedInstances") (EVar "rest"))))))))) (lgb "superCounts" (clause () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PTuple (PVar "key") (PVar "count"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EDictApp "count")) (EVar "table")))) (EMethodRef "empty")) (EFieldAccess (EVar "facts") "factSupers")))) (lgb "requireCounts" (clause () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PTuple (PVar "key") (PVar "count"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EDictApp "count")) (EVar "table")))) (EMethodRef "empty")) (EFieldAccess (EVar "facts") "factRequires")))) (lgb "count" (clause ((PVar "table") (PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "table"))))) (lgb "slots" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple (PVar "iface") (PVar "methods")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "reserveSlots") (EVar "state")) (EVar "iface")) (EApp (EApp (EDictApp "count") (EVar "superCounts")) (EVar "iface"))) (EVar "methods"))) (ELam (PWild) (EApp (EVar "slots") (EVar "rest")))))) (lgb "instances" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple (PVar "key") (PVar "table")) (PVar "rest"))) (ELet false (PVar "iface") (EFieldAccess (EAnnot (EVar "table") (TyCon "InstanceTable")) "iface") (ELet false (PVar "supers") (EApp (EApp (EDictApp "count") (EVar "superCounts")) (EVar "iface")) (ELet false (PVar "requirements") (EApp (EApp (EDictApp "count") (EVar "requireCounts")) (EVar "key")) (ELet false (PVar "methods") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "iface")) (EFieldAccess (EFieldAccess (EVar "plan") "methodTables") "slots"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "imported")) (EApp (EVar "Ok") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryReference") (EVar "iface")) (EVar "key")) (EVar "supers")) (EVar "requirements")) (EApp (EMethodRef "length") (EVar "methods"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fillSlots") (EVar "state")) (EVar "groups")) (EVar "key")) (EVar "iface")) (EVar "supers")) (EVar "requirements")) (EVar "methods")) (EFieldAccess (EVar "table") "fills"))) (ELam ((PVar "filled")) (EApp (EVar "Ok") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryTemplate") (EVar "iface")) (EVar "key")) (EVar "filled")) (EVar "supers")) (EVar "requirements")))))))) (ELam ((PVar "index")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "dictionaries")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "DictionaryLayout") (EMethodRef "index")) (EVar "supers")) (EVar "requirements")) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "imported")))) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries")))) (EApp (EVar "instances") (EVar "rest")))))))))))) (EApp (EVar "start") (ELit LUnit))))
