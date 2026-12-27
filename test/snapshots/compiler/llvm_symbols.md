# META
source_lines=440
stages=DESUGAR,MARK
# SOURCE
-- The physical symbols of one LLVM module under emission: each function and
-- global variable the emitter declares or defines, the prototype it gave, and the
-- binding whose emission wrote it.  A definition, declaration or direct call
-- that contradicts the registry is a `SymbolDefect`, which the emitter returns
-- to its driver instead of a module text.
--
-- LLVM has one namespace for functions and global variables, and its text format
-- refuses a name written twice, even as two identical `declare`s.  So a second
-- definition of a name, or a declaration of a name already defined, is a defect.
-- A declaration repeated with the same signature is the one thing the registry
-- accepts twice; the emitter writes it once.
--
-- A function may be called before it is defined (`@mdk_program_main` is emitted
-- before every function it calls), so a call to a name with no entry yet waits,
-- and so does a use of a name's address: a call is judged against the prototype
-- when that arrives, and whatever still waits
-- once the module is complete is `unresolved`.  A whole module (no prelude
-- object) is the only Medaka code in its link, so there a generated symbol that is
-- only declared is unresolved too; a module half declares the other half's.

import support.diag_codes.{DiagCode(..)}
import support.ordmap.{
  OrdMap, omDelete, omEmpty, omHasKey, omInsert, omKeys, omLookup
}
import support.symbol_origin.{SymbolOrigin, bindingOf, placeOf}
import support.util.{joinWith, reverseL}

-- A global name, without its `@`.  `Generated` is a symbol the emitter writes a
-- definition for, in this emission or in the other half of a prelude-object
-- build; `Foreign` is one the link supplies (the runtime, a user FFI symbol, a
-- site-trap entry, an `llvm.*` intrinsic).  Neither is a failure, so `Result`
-- would misread it.
-- lint-disable-next-line rule-clone-type
public export data LlvmSymbol =
  | Generated String
  | Foreign String
  deriving (Eq, Debug)

-- One parameter: its LLVM type and trailing attributes/register name,
-- empty where a declaration names none.
public export data LlvmParam = LlvmParam String String deriving (Eq, Debug)

-- What a declaration or definition says the symbol is: a function with its
-- return type, parameters and the attributes written after its parameter list
-- (` noinline`, ` noreturn`, or ""), or a global variable of a value type.
public export data CallConvention = CCall | TailCC | FastCC deriving (Eq, Debug)

export
callConventionText : CallConvention -> String
callConventionText CCall = ""
callConventionText TailCC = "tailcc "
callConventionText FastCC = "fastcc "

public export data Prototype =
  | FuncProto CallConvention String (List LlvmParam) String
  | DataProto String
  deriving (Eq, Debug)

-- A direct call: the return type it expects and the types of its operands.
public export data CallShape =
  CallShape CallConvention String (List String)
  deriving (Eq, Debug)

-- Whether the module is the only Medaka code in its link.
public export data ModuleScope = WholeModule | ModuleHalf deriving (Eq, Debug)

public export data SymbolDefect =
  | DuplicateDefinition String SymbolOrigin SymbolOrigin  -- the name, where it was written again, where it was first written
  -- the name, the prototype written again, the one written first, where each was
  -- written
  | PrototypeConflict String Prototype Prototype SymbolOrigin SymbolOrigin
  -- the function, the call's shape, the prototype, the call, the declaration
  | ShapeMismatch String CallShape Prototype SymbolOrigin SymbolOrigin
  -- a function some call names, or a generated symbol a whole module only
  -- declares, that nothing in the module defines
  | UndefinedReference String SymbolOrigin
  | UncheckedText String SymbolOrigin
  deriving (Eq, Debug)

data Binding = Declared | Defined deriving (Eq)

data Entry = Entry Binding LlvmSymbol Prototype SymbolOrigin

-- a call, with its shape, or a reference to an address, still waiting for its
-- symbol
data Waiting = Waiting (Option CallShape) SymbolOrigin

export data SymbolRegistry = SymbolRegistry {
  scope : ModuleScope,
  entries : OrdMap Entry,
  waiting : OrdMap (List Waiting),
  excused : OrdMap Unit,
  -- every name whose address some instruction uses (`checkRef`)
  referenced : OrdMap Unit,
}

export
emptyRegistry : ModuleScope -> SymbolRegistry
emptyRegistry scope = SymbolRegistry {
  scope = scope,
  entries = omEmpty,
  waiting = omEmpty,
  excused = omEmpty,
  referenced = omEmpty,
}

-- the global name, without its `@`
export
symbolName : LlvmSymbol -> String
symbolName (Generated n) = n
symbolName (Foreign n) = n

-- A symbol the module receives rather than defines: an `external` global, or a
-- function `declare`.
export
declareSymbol : LlvmSymbol ->
  Prototype ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
declareSymbol sym proto origin reg =
  let name = symbolName sym
  match omLookup name reg.entries
    None => settle name (Entry Declared sym proto origin) reg
    Some (Entry Declared _ first at) =>
      if sameSignature proto first then
        Ok reg
      else
        Err (PrototypeConflict name proto first origin at)
    Some (Entry Defined _ first at) =>
      Err (secondWrite name proto origin first at)

-- A function the emitter writes a body for, or a global variable it gives
-- storage.
export
defineSymbol : LlvmSymbol ->
  Prototype ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
defineSymbol sym proto origin reg = writeOnce Defined sym proto origin reg

-- A declaration the module writes each time it is registered (a row of the
-- runtime preamble), so an earlier entry for its name, however compatible, is a
-- second write.
export
declareOnce : LlvmSymbol ->
  Prototype ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
declareOnce sym proto origin reg = writeOnce Declared sym proto origin reg

writeOnce : Binding ->
  LlvmSymbol ->
  Prototype ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
writeOnce binding sym proto origin reg =
  let name = symbolName sym
  match omLookup name reg.entries
    None => settle name (Entry binding sym proto origin) reg
    Some (Entry _ _ first at) => Err (secondWrite name proto origin first at)

-- The defect of writing [name] again with [proto] where [first] was written: a
-- function and a global variable are two things under one name, and so are two
-- of either alike; two of either that disagree contradict each other.
secondWrite : String ->
  Prototype ->
  SymbolOrigin ->
  Prototype ->
  SymbolOrigin ->
  SymbolDefect
secondWrite name proto origin first at =
  if sameKind proto first && not (sameSignature proto first) then
    PrototypeConflict name proto first origin at
  else
    DuplicateDefinition name origin at

sameKind : Prototype -> Prototype -> Bool
sameKind (FuncProto _ _ _ _) (FuncProto _ _ _ _) = True
sameKind (DataProto _) (DataProto _) = True
sameKind _ _ = False

-- Two prototypes name the same LLVM type: register names and attributes aside.
sameSignature : Prototype -> Prototype -> Bool
sameSignature (FuncProto cc1 r1 ps1 _) (FuncProto cc2 r2 ps2 _) =
  cc1 == cc2 && r1 == r2 && map paramType ps1 == map paramType ps2
sameSignature (DataProto t1) (DataProto t2) = t1 == t2
sameSignature _ _ = False

paramType : LlvmParam -> String
paramType (LlvmParam t _) = t

-- record [entry] for [name], then judge every call that waited for it
settle : String -> Entry -> SymbolRegistry -> Result SymbolDefect SymbolRegistry
settle name entry reg =
  let reg2 = { reg |
    entries = omInsert name entry reg.entries,
    waiting = omDelete name reg.waiting,
  }
  match omLookup name reg.waiting
    None => Ok reg2
    Some calls => judgeWaiting name entry (reverseL calls) reg2

judgeWaiting : String ->
  Entry ->
  List Waiting ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
judgeWaiting name entry xs0 reg = go xs0
  where
    go [] = Ok reg
    go ((Waiting (Some shape) at) :: rest) =
      match callDefect name shape at entry
        Some d => Err d
        None => go rest
    go ((Waiting None _) :: rest) = go rest

callDefect : String -> CallShape -> SymbolOrigin -> Entry -> Option SymbolDefect
callDefect name (shape@(CallShape convention ret operands)) at (Entry _ _ proto declared) =
  match proto
    FuncProto declaredConvention r ps _ =>
      if convention == declaredConvention
        && r == ret
        && map paramType ps == operands then
        None
      else
        Some (ShapeMismatch name shape proto at declared)
    DataProto _ => Some (ShapeMismatch name shape proto at declared)

-- A direct call of a function with [shape].
export
checkCall : LlvmSymbol ->
  CallShape ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
checkCall sym shape origin reg =
  let name = symbolName sym
  match omLookup name reg.entries
    Some entry => match callDefect name shape origin entry
      Some d => Err d
      None => Ok reg
    None => Ok (wait name (Waiting (Some shape) origin) reg)

-- A use of [sym]'s address: a load or store of a global variable, or a
-- function taken as a code pointer.  Any entry answers it; with none yet, it
-- waits like a call.
export
checkRef : LlvmSymbol ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
checkRef sym origin reg0 =
  let name = symbolName sym
  let reg = { reg0 | referenced = omInsert name () reg0.referenced }
  if omHasKey name reg.entries then
    Ok reg
  else
    Ok (wait name (Waiting None origin) reg)

-- Whether some instruction uses [name]'s address rather than calling it.
export
isReferenced : String -> SymbolRegistry -> Bool
isReferenced name reg = omHasKey name reg.referenced

-- The registry with each tailcc function in [names] registered as fastcc, the
-- convention the module's text gives the functions `fastDefines` in
-- backend/llvm_text_coverage.mdk chooses.
export
retuneRegistry : List String -> SymbolRegistry -> SymbolRegistry
retuneRegistry [] reg = reg
retuneRegistry (name :: rest) reg = match omLookup name reg.entries
  Some (Entry binding sym (FuncProto TailCC ret ps attrs) at) => retuneRegistry
    rest
    { reg |
      entries =
        omInsert
          name
          (Entry binding sym (FuncProto FastCC ret ps attrs) at)
          reg.entries,
    }
  _ => retuneRegistry rest reg

-- The attribute that keeps LLVM from shrink-wrapping a function
-- (`unwrappedDefines` in backend/llvm_text_coverage.mdk). Of the attributes that
-- do, it is the one that generates the code of the function as before.
unwrappedAttribute : String
unwrappedAttribute = " sanitize_thread"

-- The registry with `unwrappedAttribute` on each function in [names].
export
unwrapRegistry : List String -> SymbolRegistry -> SymbolRegistry
unwrapRegistry names reg0 = fold unwrap reg0 names
  where
    unwrap reg name = match omLookup name reg.entries
      Some (Entry binding sym (FuncProto convention ret ps attrs) at) =>
        let proto = FuncProto convention ret ps (attrs ++ unwrappedAttribute)
        { reg |
          entries = omInsert name (Entry binding sym proto at) reg.entries,
        }
      _ => reg

-- The prototype [name] is registered with.
export
registeredPrototype : SymbolRegistry -> String -> Option Prototype
registeredPrototype reg name =
  map ((Entry _ _ proto _) => proto) (omLookup name reg.entries)

wait : String -> Waiting -> SymbolRegistry -> SymbolRegistry
wait name w reg =
  let earlier = optionOr [] (omLookup name reg.waiting)
  { reg | waiting = omInsert name (w :: earlier) reg.waiting }

-- [sym]'s definer recorded a gap instead of defining it, so a call of it is the
-- gap's to report, not the registry's.
export
excuseSymbol : LlvmSymbol -> SymbolRegistry -> SymbolRegistry
excuseSymbol sym reg =
  { reg | excused = omInsert (symbolName sym) () reg.excused }

-- The names some call or reference still waits for, in name order.
export
waitingNames : SymbolRegistry -> List String
waitingNames reg = omKeys reg.waiting

-- Once the module is complete: one defect for each name some call or reference
-- still waits for, at its first use, in name order; then, in a whole module, one for each
-- generated symbol it only declares.
export
unresolved : SymbolRegistry -> List SymbolDefect
unresolved reg =
  flatMap (unresolvedAt reg) (omKeys reg.waiting)
    ++ (match reg.scope
      WholeModule => flatMap (declaredOnly reg) (omKeys reg.entries)
      ModuleHalf => [])

unresolvedAt : SymbolRegistry -> String -> List SymbolDefect
unresolvedAt reg name =
  if omHasKey name reg.excused then
    []
  else match omLookup name reg.waiting
    None => []
    Some calls => match reverseL calls
      [] => []
      (Waiting _ at) :: _ => [UndefinedReference name at]

declaredOnly : SymbolRegistry -> String -> List SymbolDefect
declaredOnly reg name = match omLookup name reg.entries
  Some (Entry Declared (Generated _) _ at) => [UndefinedReference name at]
  _ => []

-- ── rendering ───────────────────────────────────────────────────────────────

-- `<ret> @<name>(<params>)<attrs>`: a function's head as `define` and `declare`
-- both write it.
export
prototypeText : String -> Prototype -> String
prototypeText name (FuncProto convention ret ps attrs) =
  "\{callConventionText convention}\{ret} @\{name}(\{joinWith ", " (map paramText ps)})\{attrs}"
prototypeText name (DataProto t) = "@\{name} : \{t}"

paramText : LlvmParam -> String
paramText (LlvmParam t "") = t
paramText (LlvmParam t r) = "\{t} \{r}"

export
defectCode : SymbolDefect -> DiagCode
defectCode (DuplicateDefinition _ _ _) = EPhysDuplicate
defectCode (PrototypeConflict _ _ _ _ _) = EPhysShape
defectCode (ShapeMismatch _ _ _ _ _) = EPhysShape
defectCode (UndefinedReference _ _) = EPhysUndefined

defectCode (UncheckedText _ _) = EPhysUnchecked

-- The binding and position the defect is reported at.
export
defectOrigin : SymbolDefect -> SymbolOrigin
defectOrigin (DuplicateDefinition _ at _) = at
defectOrigin (PrototypeConflict _ _ _ at _) = at
defectOrigin (ShapeMismatch _ _ _ at _) = at
defectOrigin (UndefinedReference _ at) = at

defectOrigin (UncheckedText _ at) = at

export
defectMessage : SymbolDefect -> String
defectMessage (DuplicateDefinition name at first) =
  "in \{bindingOf at}: the LLVM module would write `@\{name}` twice, here and in \{placeOf first}; a module may declare or define a name once"
defectMessage (PrototypeConflict name proto first at earlier) =
  "in \{bindingOf at}: `@\{name}` is written here as `\{prototypeText name proto}`, but \{placeOf earlier} wrote it as `\{prototypeText name first}`"
defectMessage (ShapeMismatch name shape proto at declared) =
  "in \{bindingOf at}: a call of `@\{name}` has shape `\{shapeText shape}`, but \{placeOf declared} gives it `\{prototypeText name proto}`"
defectMessage (UndefinedReference name at) =
  "in \{bindingOf at}: the LLVM module refers to `@\{name}`, which nothing in it defines"

defectMessage (UncheckedText reason at) =
  "in \{bindingOf at}: LLVM text has no valid checked-call receipt (\{reason})"

shapeText : CallShape -> String
shapeText (CallShape convention ret operands) =
  "\{callConventionText convention}\{ret} (\{joinWith ", " operands})"

public export data SymbolLinkage =
  | SymbolDeclared
  | SymbolDefined
  deriving (Eq, Debug)

public export data SymbolDeclaration =
  SymbolDeclaration LlvmSymbol Prototype SymbolLinkage SymbolOrigin
  deriving (Eq, Debug)

export
declarations : SymbolRegistry -> List SymbolDeclaration
-- Each target has a nominal declaration inventory and registry entry type.
-- lint-disable-next-line rule-duplicate-body
declarations reg = flatMap (declarationAt reg) (omKeys reg.entries)

declarationAt : SymbolRegistry -> String -> List SymbolDeclaration
declarationAt reg name = match omLookup name reg.entries
  None => []
  Some (Entry binding sym proto origin) => [
    SymbolDeclaration
      sym
      proto
      (match binding
        Declared => SymbolDeclared
        Defined => SymbolDefined)
      origin,
  ]

export
isExcused : LlvmSymbol -> SymbolRegistry -> Bool
isExcused sym reg = omHasKey (symbolName sym) reg.excused

export
registryScope : SymbolRegistry -> ModuleScope
registryScope reg = reg.scope
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" false) (mem "bindingOf" false) (mem "placeOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false))))
(DData Public "LlvmSymbol" () ((variant "Generated" (ConPos (TyCon "String"))) (variant "Foreign" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "LlvmSymbol")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Generated" (PVar "$der$a0")) (PCon "Generated" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Foreign" (PVar "$der$a0")) (PCon "Foreign" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "LlvmSymbol")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Generated" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Generated ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Foreign" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Foreign ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "LlvmParam" () ((variant "LlvmParam" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "LlvmParam")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LlvmParam" (PVar "$der$a0") (PVar "$der$a1")) (PCon "LlvmParam" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "LlvmParam")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LlvmParam" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LlvmParam ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "CallConvention" () ((variant "CCall" (ConPos)) (variant "TailCC" (ConPos)) (variant "FastCC" (ConPos))) ())
(DImpl true "Eq" ((TyCon "CallConvention")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "CCall") (PCon "CCall")) () (EVar "True")) (arm (PTuple (PCon "TailCC") (PCon "TailCC")) () (EVar "True")) (arm (PTuple (PCon "FastCC") (PCon "FastCC")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "CallConvention")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "CCall") () (ELit (LString "CCall"))) (arm (PCon "TailCC") () (ELit (LString "TailCC"))) (arm (PCon "FastCC") () (ELit (LString "FastCC")))))))
(DTypeSig true "callConventionText" (TyFun (TyCon "CallConvention") (TyCon "String")))
(DFunDef false "callConventionText" ((PCon "CCall")) (ELit (LString "")))
(DFunDef false "callConventionText" ((PCon "TailCC")) (ELit (LString "tailcc ")))
(DFunDef false "callConventionText" ((PCon "FastCC")) (ELit (LString "fastcc ")))
(DData Public "Prototype" () ((variant "FuncProto" (ConPos (TyCon "CallConvention") (TyCon "String") (TyApp (TyCon "List") (TyCon "LlvmParam")) (TyCon "String"))) (variant "DataProto" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Prototype")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FuncProto" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "FuncProto" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "DataProto" (PVar "$der$a0")) (PCon "DataProto" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Prototype")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "FuncProto" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FuncProto ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "DataProto" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DataProto ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "CallShape" () ((variant "CallShape" (ConPos (TyCon "CallConvention") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "CallShape")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "CallShape" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "CallShape" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "CallShape")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "CallShape" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CallShape ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DData Public "ModuleScope" () ((variant "WholeModule" (ConPos)) (variant "ModuleHalf" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ModuleScope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "WholeModule") (PCon "WholeModule")) () (EVar "True")) (arm (PTuple (PCon "ModuleHalf") (PCon "ModuleHalf")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ModuleScope")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "WholeModule") () (ELit (LString "WholeModule"))) (arm (PCon "ModuleHalf") () (ELit (LString "ModuleHalf")))))))
(DData Public "SymbolDefect" () ((variant "DuplicateDefinition" (ConPos (TyCon "String") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "PrototypeConflict" (ConPos (TyCon "String") (TyCon "Prototype") (TyCon "Prototype") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "ShapeMismatch" (ConPos (TyCon "String") (TyCon "CallShape") (TyCon "Prototype") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "UndefinedReference" (ConPos (TyCon "String") (TyCon "SymbolOrigin"))) (variant "UncheckedText" (ConPos (TyCon "String") (TyCon "SymbolOrigin")))) ())
(DImpl true "Eq" ((TyCon "SymbolDefect")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DuplicateDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "DuplicateDefinition" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "PrototypeConflict" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "PrototypeConflict" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "ShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "ShapeMismatch" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "UndefinedReference" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UndefinedReference" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "UncheckedText" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UncheckedText" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SymbolDefect")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DuplicateDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "PrototypeConflict" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PrototypeConflict ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "ShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ShapeMismatch ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "UndefinedReference" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UndefinedReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "UncheckedText" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UncheckedText ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Private "Binding" () ((variant "Declared" (ConPos)) (variant "Defined" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Binding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Declared") (PCon "Declared")) () (EVar "True")) (arm (PTuple (PCon "Defined") (PCon "Defined")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Private "Entry" () ((variant "Entry" (ConPos (TyCon "Binding") (TyCon "LlvmSymbol") (TyCon "Prototype") (TyCon "SymbolOrigin")))) ())
(DData Private "Waiting" () ((variant "Waiting" (ConPos (TyApp (TyCon "Option") (TyCon "CallShape")) (TyCon "SymbolOrigin")))) ())
(DData Abstract "SymbolRegistry" () ((variant "SymbolRegistry" (ConNamed (field "scope" (TyCon "ModuleScope")) (field "entries" (TyApp (TyCon "OrdMap") (TyCon "Entry"))) (field "waiting" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Waiting")))) (field "excused" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "referenced" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "emptyRegistry" (TyFun (TyCon "ModuleScope") (TyCon "SymbolRegistry")))
(DFunDef false "emptyRegistry" ((PVar "scope")) (ERecordCreate "SymbolRegistry" ((fa "scope" (EVar "scope")) (fa "entries" (EVar "omEmpty")) (fa "waiting" (EVar "omEmpty")) (fa "excused" (EVar "omEmpty")) (fa "referenced" (EVar "omEmpty")))))
(DTypeSig true "symbolName" (TyFun (TyCon "LlvmSymbol") (TyCon "String")))
(DFunDef false "symbolName" ((PCon "Generated" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "Foreign" (PVar "n"))) (EVar "n"))
(DTypeSig true "declareSymbol" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "declareSymbol" ((PVar "sym") (PVar "proto") (PVar "origin") (PVar "reg")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "symbolName") (EVar "sym"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "settle") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "Entry") (EVar "Declared")) (EVar "sym")) (EVar "proto")) (EVar "origin"))) (EVar "reg"))) (arm (PCon "Some" (PCon "Entry" (PCon "Declared") PWild (PVar "first") (PVar "at"))) () (EIf (EApp (EApp (EVar "sameSignature") (EVar "proto")) (EVar "first")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "PrototypeConflict") (EVar "name")) (EVar "proto")) (EVar "first")) (EVar "origin")) (EVar "at"))))) (arm (PCon "Some" (PCon "Entry" (PCon "Defined") PWild (PVar "first") (PVar "at"))) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "secondWrite") (EVar "name")) (EVar "proto")) (EVar "origin")) (EVar "first")) (EVar "at"))))))))
(DTypeSig true "defineSymbol" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "defineSymbol" ((PVar "sym") (PVar "proto") (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EApp (EVar "writeOnce") (EVar "Defined")) (EVar "sym")) (EVar "proto")) (EVar "origin")) (EVar "reg")))
(DTypeSig true "declareOnce" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "declareOnce" ((PVar "sym") (PVar "proto") (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EApp (EVar "writeOnce") (EVar "Declared")) (EVar "sym")) (EVar "proto")) (EVar "origin")) (EVar "reg")))
(DTypeSig false "writeOnce" (TyFun (TyCon "Binding") (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))))
(DFunDef false "writeOnce" ((PVar "binding") (PVar "sym") (PVar "proto") (PVar "origin") (PVar "reg")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "symbolName") (EVar "sym"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "settle") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "Entry") (EVar "binding")) (EVar "sym")) (EVar "proto")) (EVar "origin"))) (EVar "reg"))) (arm (PCon "Some" (PCon "Entry" PWild PWild (PVar "first") (PVar "at"))) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "secondWrite") (EVar "name")) (EVar "proto")) (EVar "origin")) (EVar "first")) (EVar "at"))))))))
(DTypeSig false "secondWrite" (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyCon "SymbolDefect")))))))
(DFunDef false "secondWrite" ((PVar "name") (PVar "proto") (PVar "origin") (PVar "first") (PVar "at")) (EIf (EBinOp "&&" (EApp (EApp (EVar "sameKind") (EVar "proto")) (EVar "first")) (EApp (EVar "not") (EApp (EApp (EVar "sameSignature") (EVar "proto")) (EVar "first")))) (EApp (EApp (EApp (EApp (EApp (EVar "PrototypeConflict") (EVar "name")) (EVar "proto")) (EVar "first")) (EVar "origin")) (EVar "at")) (EApp (EApp (EApp (EVar "DuplicateDefinition") (EVar "name")) (EVar "origin")) (EVar "at"))))
(DTypeSig false "sameKind" (TyFun (TyCon "Prototype") (TyFun (TyCon "Prototype") (TyCon "Bool"))))
(DFunDef false "sameKind" ((PCon "FuncProto" PWild PWild PWild PWild) (PCon "FuncProto" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "sameKind" ((PCon "DataProto" PWild) (PCon "DataProto" PWild)) (EVar "True"))
(DFunDef false "sameKind" (PWild PWild) (EVar "False"))
(DTypeSig false "sameSignature" (TyFun (TyCon "Prototype") (TyFun (TyCon "Prototype") (TyCon "Bool"))))
(DFunDef false "sameSignature" ((PCon "FuncProto" (PVar "cc1") (PVar "r1") (PVar "ps1") PWild) (PCon "FuncProto" (PVar "cc2") (PVar "r2") (PVar "ps2") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "cc1") (EVar "cc2")) (EBinOp "==" (EVar "r1") (EVar "r2"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "paramType")) (EVar "ps1")) (EApp (EApp (EVar "map") (EVar "paramType")) (EVar "ps2")))))
(DFunDef false "sameSignature" ((PCon "DataProto" (PVar "t1")) (PCon "DataProto" (PVar "t2"))) (EBinOp "==" (EVar "t1") (EVar "t2")))
(DFunDef false "sameSignature" (PWild PWild) (EVar "False"))
(DTypeSig false "paramType" (TyFun (TyCon "LlvmParam") (TyCon "String")))
(DFunDef false "paramType" ((PCon "LlvmParam" (PVar "t") PWild)) (EVar "t"))
(DTypeSig false "settle" (TyFun (TyCon "String") (TyFun (TyCon "Entry") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "settle" ((PVar "name") (PVar "entry") (PVar "reg")) (EBlock (DoLet false false (PVar "reg2") (ERecordUpdate (EVar "reg") ((fa "entries" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "entry")) (EFieldAccess (EVar "reg") "entries"))) (fa "waiting" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "reg") "waiting")))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "waiting")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "reg2"))) (arm (PCon "Some" (PVar "calls")) () (EApp (EApp (EApp (EApp (EVar "judgeWaiting") (EVar "name")) (EVar "entry")) (EApp (EVar "reverseL") (EVar "calls"))) (EVar "reg2")))))))
(DTypeSig false "judgeWaiting" (TyFun (TyCon "String") (TyFun (TyCon "Entry") (TyFun (TyApp (TyCon "List") (TyCon "Waiting")) (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "judgeWaiting" ((PVar "name") (PVar "entry") (PVar "xs0") (PVar "reg")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EVar "reg"))) (clause ((PCons (PCon "Waiting" (PCon "Some" (PVar "shape")) (PVar "at")) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "callDefect") (EVar "name")) (EVar "shape")) (EVar "at")) (EVar "entry")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "Waiting" (PCon "None") PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "callDefect" (TyFun (TyCon "String") (TyFun (TyCon "CallShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyCon "SymbolDefect")))))))
(DFunDef false "callDefect" ((PVar "name") (PAs "shape" (PCon "CallShape" (PVar "convention") (PVar "ret") (PVar "operands"))) (PVar "at") (PCon "Entry" PWild PWild (PVar "proto") (PVar "declared"))) (EMatch (EVar "proto") (arm (PCon "FuncProto" (PVar "declaredConvention") (PVar "r") (PVar "ps") PWild) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "convention") (EVar "declaredConvention")) (EBinOp "==" (EVar "r") (EVar "ret"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "paramType")) (EVar "ps")) (EVar "operands"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "ShapeMismatch") (EVar "name")) (EVar "shape")) (EVar "proto")) (EVar "at")) (EVar "declared"))))) (arm (PCon "DataProto" PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "ShapeMismatch") (EVar "name")) (EVar "shape")) (EVar "proto")) (EVar "at")) (EVar "declared"))))))
(DTypeSig true "checkCall" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "CallShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "checkCall" ((PVar "sym") (PVar "shape") (PVar "origin") (PVar "reg")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "symbolName") (EVar "sym"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PVar "entry")) () (EMatch (EApp (EApp (EApp (EApp (EVar "callDefect") (EVar "name")) (EVar "shape")) (EVar "origin")) (EVar "entry")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "reg"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "wait") (EVar "name")) (EApp (EApp (EVar "Waiting") (EApp (EVar "Some") (EVar "shape"))) (EVar "origin"))) (EVar "reg"))))))))
(DTypeSig true "checkRef" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "checkRef" ((PVar "sym") (PVar "origin") (PVar "reg0")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "symbolName") (EVar "sym"))) (DoLet false false (PVar "reg") (ERecordUpdate (EVar "reg0") ((fa "referenced" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "reg0") "referenced")))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "wait") (EVar "name")) (EApp (EApp (EVar "Waiting") (EVar "None")) (EVar "origin"))) (EVar "reg")))))))
(DTypeSig true "isReferenced" (TyFun (TyCon "String") (TyFun (TyCon "SymbolRegistry") (TyCon "Bool"))))
(DFunDef false "isReferenced" ((PVar "name") (PVar "reg")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "reg") "referenced")))
(DTypeSig true "retuneRegistry" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "retuneRegistry" ((PList) (PVar "reg")) (EVar "reg"))
(DFunDef false "retuneRegistry" ((PCons (PVar "name") (PVar "rest")) (PVar "reg")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PCon "Entry" (PVar "binding") (PVar "sym") (PCon "FuncProto" (PCon "TailCC") (PVar "ret") (PVar "ps") (PVar "attrs")) (PVar "at"))) () (EApp (EApp (EVar "retuneRegistry") (EVar "rest")) (ERecordUpdate (EVar "reg") ((fa "entries" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "Entry") (EVar "binding")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "FastCC")) (EVar "ret")) (EVar "ps")) (EVar "attrs"))) (EVar "at"))) (EFieldAccess (EVar "reg") "entries"))))))) (arm PWild () (EApp (EApp (EVar "retuneRegistry") (EVar "rest")) (EVar "reg")))))
(DTypeSig false "unwrappedAttribute" (TyCon "String"))
(DFunDef false "unwrappedAttribute" () (ELit (LString " sanitize_thread")))
(DTypeSig true "unwrapRegistry" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "unwrapRegistry" ((PVar "names") (PVar "reg0")) (ELetGroup ((lgb "unwrap" (clause ((PVar "reg") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PCon "Entry" (PVar "binding") (PVar "sym") (PCon "FuncProto" (PVar "convention") (PVar "ret") (PVar "ps") (PVar "attrs")) (PVar "at"))) () (EBlock (DoLet false false (PVar "proto") (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "convention")) (EVar "ret")) (EVar "ps")) (EBinOp "++" (EVar "attrs") (EVar "unwrappedAttribute")))) (DoExpr (ERecordUpdate (EVar "reg") ((fa "entries" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "Entry") (EVar "binding")) (EVar "sym")) (EVar "proto")) (EVar "at"))) (EFieldAccess (EVar "reg") "entries")))))))) (arm PWild () (EVar "reg")))))) (EApp (EApp (EApp (EVar "fold") (EVar "unwrap")) (EVar "reg0")) (EVar "names"))))
(DTypeSig true "registeredPrototype" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Prototype")))))
(DFunDef false "registeredPrototype" ((PVar "reg") (PVar "name")) (EApp (EApp (EVar "map") (ELam ((PCon "Entry" PWild PWild (PVar "proto") PWild)) (EVar "proto"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries"))))
(DTypeSig false "wait" (TyFun (TyCon "String") (TyFun (TyCon "Waiting") (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry")))))
(DFunDef false "wait" ((PVar "name") (PVar "w") (PVar "reg")) (EBlock (DoLet false false (PVar "earlier") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "waiting")))) (DoExpr (ERecordUpdate (EVar "reg") ((fa "waiting" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "w") (EVar "earlier"))) (EFieldAccess (EVar "reg") "waiting"))))))))
(DTypeSig true "excuseSymbol" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "excuseSymbol" ((PVar "sym") (PVar "reg")) (ERecordUpdate (EVar "reg") ((fa "excused" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "symbolName") (EVar "sym"))) (ELit LUnit)) (EFieldAccess (EVar "reg") "excused"))))))
(DTypeSig true "waitingNames" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "waitingNames" ((PVar "reg")) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "waiting")))
(DTypeSig true "unresolved" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDefect"))))
(DFunDef false "unresolved" ((PVar "reg")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "unresolvedAt") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "waiting"))) (EMatch (EFieldAccess (EVar "reg") "scope") (arm (PCon "WholeModule") () (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredOnly") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "entries")))) (arm (PCon "ModuleHalf") () (EListLit)))))
(DTypeSig false "unresolvedAt" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "unresolvedAt" ((PVar "reg") (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "reg") "excused")) (EListLit) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "waiting")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "calls")) () (EMatch (EApp (EVar "reverseL") (EVar "calls")) (arm (PList) () (EListLit)) (arm (PCons (PCon "Waiting" PWild (PVar "at")) PWild) () (EListLit (EApp (EApp (EVar "UndefinedReference") (EVar "name")) (EVar "at")))))))))
(DTypeSig false "declaredOnly" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "declaredOnly" ((PVar "reg") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PCon "Entry" (PCon "Declared") (PCon "Generated" PWild) PWild (PVar "at"))) () (EListLit (EApp (EApp (EVar "UndefinedReference") (EVar "name")) (EVar "at")))) (arm PWild () (EListLit))))
(DTypeSig true "prototypeText" (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyCon "String"))))
(DFunDef false "prototypeText" ((PVar "name") (PCon "FuncProto" (PVar "convention") (PVar "ret") (PVar "ps") (PVar "attrs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "callConventionText") (EVar "convention")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " @"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "paramText")) (EVar "ps"))))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "attrs"))) (ELit (LString ""))))
(DFunDef false "prototypeText" ((PVar "name") (PCon "DataProto" (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))
(DTypeSig false "paramText" (TyFun (TyCon "LlvmParam") (TyCon "String")))
(DFunDef false "paramText" ((PCon "LlvmParam" (PVar "t") (PLit (LString "")))) (EVar "t"))
(DFunDef false "paramText" ((PCon "LlvmParam" (PVar "t") (PVar "r"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))
(DTypeSig true "defectCode" (TyFun (TyCon "SymbolDefect") (TyCon "DiagCode")))
(DFunDef false "defectCode" ((PCon "DuplicateDefinition" PWild PWild PWild)) (EVar "EPhysDuplicate"))
(DFunDef false "defectCode" ((PCon "PrototypeConflict" PWild PWild PWild PWild PWild)) (EVar "EPhysShape"))
(DFunDef false "defectCode" ((PCon "ShapeMismatch" PWild PWild PWild PWild PWild)) (EVar "EPhysShape"))
(DFunDef false "defectCode" ((PCon "UndefinedReference" PWild PWild)) (EVar "EPhysUndefined"))
(DFunDef false "defectCode" ((PCon "UncheckedText" PWild PWild)) (EVar "EPhysUnchecked"))
(DTypeSig true "defectOrigin" (TyFun (TyCon "SymbolDefect") (TyCon "SymbolOrigin")))
(DFunDef false "defectOrigin" ((PCon "DuplicateDefinition" PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "PrototypeConflict" PWild PWild PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "ShapeMismatch" PWild PWild PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UndefinedReference" PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UncheckedText" PWild (PVar "at"))) (EVar "at"))
(DTypeSig true "defectMessage" (TyFun (TyCon "SymbolDefect") (TyCon "String")))
(DFunDef false "defectMessage" ((PCon "DuplicateDefinition" (PVar "name") (PVar "at") (PVar "first"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": the LLVM module would write `@"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` twice, here and in "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "first")))) (ELit (LString "; a module may declare or define a name once"))))
(DFunDef false "defectMessage" ((PCon "PrototypeConflict" (PVar "name") (PVar "proto") (PVar "first") (PVar "at") (PVar "earlier"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": `@"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is written here as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "proto")))) (ELit (LString "`, but "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "earlier")))) (ELit (LString " wrote it as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "first")))) (ELit (LString "`"))))
(DFunDef false "defectMessage" ((PCon "ShapeMismatch" (PVar "name") (PVar "shape") (PVar "proto") (PVar "at") (PVar "declared"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": a call of `@"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has shape `"))) (EApp (EVar "$core.display") (EApp (EVar "shapeText") (EVar "shape")))) (ELit (LString "`, but "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "declared")))) (ELit (LString " gives it `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "proto")))) (ELit (LString "`"))))
(DFunDef false "defectMessage" ((PCon "UndefinedReference" (PVar "name") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": the LLVM module refers to `@"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, which nothing in it defines"))))
(DFunDef false "defectMessage" ((PCon "UncheckedText" (PVar "reason") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": LLVM text has no valid checked-call receipt ("))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ")"))))
(DTypeSig false "shapeText" (TyFun (TyCon "CallShape") (TyCon "String")))
(DFunDef false "shapeText" ((PCon "CallShape" (PVar "convention") (PVar "ret") (PVar "operands"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "callConventionText") (EVar "convention")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "operands")))) (ELit (LString ")"))))
(DData Public "SymbolLinkage" () ((variant "SymbolDeclared" (ConPos)) (variant "SymbolDefined" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SymbolLinkage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SymbolDeclared") (PCon "SymbolDeclared")) () (EVar "True")) (arm (PTuple (PCon "SymbolDefined") (PCon "SymbolDefined")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SymbolLinkage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SymbolDeclared") () (ELit (LString "SymbolDeclared"))) (arm (PCon "SymbolDefined") () (ELit (LString "SymbolDefined")))))))
(DData Public "SymbolDeclaration" () ((variant "SymbolDeclaration" (ConPos (TyCon "LlvmSymbol") (TyCon "Prototype") (TyCon "SymbolLinkage") (TyCon "SymbolOrigin")))) ())
(DImpl true "Eq" ((TyCon "SymbolDeclaration")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SymbolDeclaration" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "SymbolDeclaration" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "SymbolDeclaration")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SymbolDeclaration" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SymbolDeclaration ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))))))))
(DTypeSig true "declarations" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDeclaration"))))
(DFunDef false "declarations" ((PVar "reg")) (EApp (EApp (EVar "flatMap") (EApp (EVar "declarationAt") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "entries"))))
(DTypeSig false "declarationAt" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDeclaration")))))
(DFunDef false "declarationAt" ((PVar "reg") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "Entry" (PVar "binding") (PVar "sym") (PVar "proto") (PVar "origin"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "SymbolDeclaration") (EVar "sym")) (EVar "proto")) (EMatch (EVar "binding") (arm (PCon "Declared") () (EVar "SymbolDeclared")) (arm (PCon "Defined") () (EVar "SymbolDefined")))) (EVar "origin"))))))
(DTypeSig true "isExcused" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "SymbolRegistry") (TyCon "Bool"))))
(DFunDef false "isExcused" ((PVar "sym") (PVar "reg")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolName") (EVar "sym"))) (EFieldAccess (EVar "reg") "excused")))
(DTypeSig true "registryScope" (TyFun (TyCon "SymbolRegistry") (TyCon "ModuleScope")))
(DFunDef false "registryScope" ((PVar "reg")) (EFieldAccess (EVar "reg") "scope"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" false) (mem "bindingOf" false) (mem "placeOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false))))
(DData Public "LlvmSymbol" () ((variant "Generated" (ConPos (TyCon "String"))) (variant "Foreign" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "LlvmSymbol")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Generated" (PVar "$der$a0")) (PCon "Generated" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Foreign" (PVar "$der$a0")) (PCon "Foreign" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "LlvmSymbol")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Generated" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Generated ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Foreign" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Foreign ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "LlvmParam" () ((variant "LlvmParam" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "LlvmParam")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LlvmParam" (PVar "$der$a0") (PVar "$der$a1")) (PCon "LlvmParam" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "LlvmParam")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LlvmParam" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LlvmParam ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "CallConvention" () ((variant "CCall" (ConPos)) (variant "TailCC" (ConPos)) (variant "FastCC" (ConPos))) ())
(DImpl true "Eq" ((TyCon "CallConvention")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "CCall") (PCon "CCall")) () (EVar "True")) (arm (PTuple (PCon "TailCC") (PCon "TailCC")) () (EVar "True")) (arm (PTuple (PCon "FastCC") (PCon "FastCC")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "CallConvention")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "CCall") () (ELit (LString "CCall"))) (arm (PCon "TailCC") () (ELit (LString "TailCC"))) (arm (PCon "FastCC") () (ELit (LString "FastCC")))))))
(DTypeSig true "callConventionText" (TyFun (TyCon "CallConvention") (TyCon "String")))
(DFunDef false "callConventionText" ((PCon "CCall")) (ELit (LString "")))
(DFunDef false "callConventionText" ((PCon "TailCC")) (ELit (LString "tailcc ")))
(DFunDef false "callConventionText" ((PCon "FastCC")) (ELit (LString "fastcc ")))
(DData Public "Prototype" () ((variant "FuncProto" (ConPos (TyCon "CallConvention") (TyCon "String") (TyApp (TyCon "List") (TyCon "LlvmParam")) (TyCon "String"))) (variant "DataProto" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Prototype")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FuncProto" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "FuncProto" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "DataProto" (PVar "$der$a0")) (PCon "DataProto" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Prototype")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "FuncProto" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FuncProto ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "DataProto" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DataProto ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "CallShape" () ((variant "CallShape" (ConPos (TyCon "CallConvention") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "CallShape")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "CallShape" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "CallShape" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "CallShape")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "CallShape" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CallShape ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DData Public "ModuleScope" () ((variant "WholeModule" (ConPos)) (variant "ModuleHalf" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ModuleScope")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "WholeModule") (PCon "WholeModule")) () (EVar "True")) (arm (PTuple (PCon "ModuleHalf") (PCon "ModuleHalf")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ModuleScope")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "WholeModule") () (ELit (LString "WholeModule"))) (arm (PCon "ModuleHalf") () (ELit (LString "ModuleHalf")))))))
(DData Public "SymbolDefect" () ((variant "DuplicateDefinition" (ConPos (TyCon "String") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "PrototypeConflict" (ConPos (TyCon "String") (TyCon "Prototype") (TyCon "Prototype") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "ShapeMismatch" (ConPos (TyCon "String") (TyCon "CallShape") (TyCon "Prototype") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "UndefinedReference" (ConPos (TyCon "String") (TyCon "SymbolOrigin"))) (variant "UncheckedText" (ConPos (TyCon "String") (TyCon "SymbolOrigin")))) ())
(DImpl true "Eq" ((TyCon "SymbolDefect")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DuplicateDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "DuplicateDefinition" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "PrototypeConflict" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "PrototypeConflict" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "ShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "ShapeMismatch" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "UndefinedReference" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UndefinedReference" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "UncheckedText" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UncheckedText" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SymbolDefect")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DuplicateDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "PrototypeConflict" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PrototypeConflict ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "ShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ShapeMismatch ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "UndefinedReference" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UndefinedReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "UncheckedText" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UncheckedText ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Private "Binding" () ((variant "Declared" (ConPos)) (variant "Defined" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Binding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Declared") (PCon "Declared")) () (EVar "True")) (arm (PTuple (PCon "Defined") (PCon "Defined")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Private "Entry" () ((variant "Entry" (ConPos (TyCon "Binding") (TyCon "LlvmSymbol") (TyCon "Prototype") (TyCon "SymbolOrigin")))) ())
(DData Private "Waiting" () ((variant "Waiting" (ConPos (TyApp (TyCon "Option") (TyCon "CallShape")) (TyCon "SymbolOrigin")))) ())
(DData Abstract "SymbolRegistry" () ((variant "SymbolRegistry" (ConNamed (field "scope" (TyCon "ModuleScope")) (field "entries" (TyApp (TyCon "OrdMap") (TyCon "Entry"))) (field "waiting" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Waiting")))) (field "excused" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "referenced" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "emptyRegistry" (TyFun (TyCon "ModuleScope") (TyCon "SymbolRegistry")))
(DFunDef false "emptyRegistry" ((PVar "scope")) (ERecordCreate "SymbolRegistry" ((fa "scope" (EVar "scope")) (fa "entries" (EVar "omEmpty")) (fa "waiting" (EVar "omEmpty")) (fa "excused" (EVar "omEmpty")) (fa "referenced" (EVar "omEmpty")))))
(DTypeSig true "symbolName" (TyFun (TyCon "LlvmSymbol") (TyCon "String")))
(DFunDef false "symbolName" ((PCon "Generated" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "Foreign" (PVar "n"))) (EVar "n"))
(DTypeSig true "declareSymbol" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "declareSymbol" ((PVar "sym") (PVar "proto") (PVar "origin") (PVar "reg")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "symbolName") (EVar "sym"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "settle") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "Entry") (EVar "Declared")) (EVar "sym")) (EVar "proto")) (EVar "origin"))) (EVar "reg"))) (arm (PCon "Some" (PCon "Entry" (PCon "Declared") PWild (PVar "first") (PVar "at"))) () (EIf (EApp (EApp (EVar "sameSignature") (EVar "proto")) (EVar "first")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "PrototypeConflict") (EVar "name")) (EVar "proto")) (EVar "first")) (EVar "origin")) (EVar "at"))))) (arm (PCon "Some" (PCon "Entry" (PCon "Defined") PWild (PVar "first") (PVar "at"))) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "secondWrite") (EVar "name")) (EVar "proto")) (EVar "origin")) (EVar "first")) (EVar "at"))))))))
(DTypeSig true "defineSymbol" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "defineSymbol" ((PVar "sym") (PVar "proto") (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EApp (EVar "writeOnce") (EVar "Defined")) (EVar "sym")) (EVar "proto")) (EVar "origin")) (EVar "reg")))
(DTypeSig true "declareOnce" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "declareOnce" ((PVar "sym") (PVar "proto") (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EApp (EVar "writeOnce") (EVar "Declared")) (EVar "sym")) (EVar "proto")) (EVar "origin")) (EVar "reg")))
(DTypeSig false "writeOnce" (TyFun (TyCon "Binding") (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))))
(DFunDef false "writeOnce" ((PVar "binding") (PVar "sym") (PVar "proto") (PVar "origin") (PVar "reg")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "symbolName") (EVar "sym"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "settle") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "Entry") (EVar "binding")) (EVar "sym")) (EVar "proto")) (EVar "origin"))) (EVar "reg"))) (arm (PCon "Some" (PCon "Entry" PWild PWild (PVar "first") (PVar "at"))) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EVar "secondWrite") (EVar "name")) (EVar "proto")) (EVar "origin")) (EVar "first")) (EVar "at"))))))))
(DTypeSig false "secondWrite" (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyCon "SymbolDefect")))))))
(DFunDef false "secondWrite" ((PVar "name") (PVar "proto") (PVar "origin") (PVar "first") (PVar "at")) (EIf (EBinOp "&&" (EApp (EApp (EVar "sameKind") (EVar "proto")) (EVar "first")) (EApp (EVar "not") (EApp (EApp (EVar "sameSignature") (EVar "proto")) (EVar "first")))) (EApp (EApp (EApp (EApp (EApp (EVar "PrototypeConflict") (EVar "name")) (EVar "proto")) (EVar "first")) (EVar "origin")) (EVar "at")) (EApp (EApp (EApp (EVar "DuplicateDefinition") (EVar "name")) (EVar "origin")) (EVar "at"))))
(DTypeSig false "sameKind" (TyFun (TyCon "Prototype") (TyFun (TyCon "Prototype") (TyCon "Bool"))))
(DFunDef false "sameKind" ((PCon "FuncProto" PWild PWild PWild PWild) (PCon "FuncProto" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "sameKind" ((PCon "DataProto" PWild) (PCon "DataProto" PWild)) (EVar "True"))
(DFunDef false "sameKind" (PWild PWild) (EVar "False"))
(DTypeSig false "sameSignature" (TyFun (TyCon "Prototype") (TyFun (TyCon "Prototype") (TyCon "Bool"))))
(DFunDef false "sameSignature" ((PCon "FuncProto" (PVar "cc1") (PVar "r1") (PVar "ps1") PWild) (PCon "FuncProto" (PVar "cc2") (PVar "r2") (PVar "ps2") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "cc1") (EVar "cc2")) (EBinOp "==" (EVar "r1") (EVar "r2"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "paramType")) (EVar "ps1")) (EApp (EApp (EMethodRef "map") (EVar "paramType")) (EVar "ps2")))))
(DFunDef false "sameSignature" ((PCon "DataProto" (PVar "t1")) (PCon "DataProto" (PVar "t2"))) (EBinOp "==" (EVar "t1") (EVar "t2")))
(DFunDef false "sameSignature" (PWild PWild) (EVar "False"))
(DTypeSig false "paramType" (TyFun (TyCon "LlvmParam") (TyCon "String")))
(DFunDef false "paramType" ((PCon "LlvmParam" (PVar "t") PWild)) (EVar "t"))
(DTypeSig false "settle" (TyFun (TyCon "String") (TyFun (TyCon "Entry") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "settle" ((PVar "name") (PVar "entry") (PVar "reg")) (EBlock (DoLet false false (PVar "reg2") (ERecordUpdate (EVar "reg") ((fa "entries" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "entry")) (EFieldAccess (EVar "reg") "entries"))) (fa "waiting" (EApp (EApp (EVar "omDelete") (EVar "name")) (EFieldAccess (EVar "reg") "waiting")))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "waiting")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "reg2"))) (arm (PCon "Some" (PVar "calls")) () (EApp (EApp (EApp (EApp (EVar "judgeWaiting") (EVar "name")) (EVar "entry")) (EApp (EVar "reverseL") (EVar "calls"))) (EVar "reg2")))))))
(DTypeSig false "judgeWaiting" (TyFun (TyCon "String") (TyFun (TyCon "Entry") (TyFun (TyApp (TyCon "List") (TyCon "Waiting")) (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "judgeWaiting" ((PVar "name") (PVar "entry") (PVar "xs0") (PVar "reg")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EVar "reg"))) (clause ((PCons (PCon "Waiting" (PCon "Some" (PVar "shape")) (PVar "at")) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "callDefect") (EVar "name")) (EVar "shape")) (EVar "at")) (EVar "entry")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "Waiting" (PCon "None") PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "callDefect" (TyFun (TyCon "String") (TyFun (TyCon "CallShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyCon "SymbolDefect")))))))
(DFunDef false "callDefect" ((PVar "name") (PAs "shape" (PCon "CallShape" (PVar "convention") (PVar "ret") (PVar "operands"))) (PVar "at") (PCon "Entry" PWild PWild (PVar "proto") (PVar "declared"))) (EMatch (EVar "proto") (arm (PCon "FuncProto" (PVar "declaredConvention") (PVar "r") (PVar "ps") PWild) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "convention") (EVar "declaredConvention")) (EBinOp "==" (EVar "r") (EVar "ret"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "paramType")) (EVar "ps")) (EVar "operands"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "ShapeMismatch") (EVar "name")) (EVar "shape")) (EVar "proto")) (EVar "at")) (EVar "declared"))))) (arm (PCon "DataProto" PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "ShapeMismatch") (EVar "name")) (EVar "shape")) (EVar "proto")) (EVar "at")) (EVar "declared"))))))
(DTypeSig true "checkCall" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "CallShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "checkCall" ((PVar "sym") (PVar "shape") (PVar "origin") (PVar "reg")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "symbolName") (EVar "sym"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PVar "entry")) () (EMatch (EApp (EApp (EApp (EApp (EVar "callDefect") (EVar "name")) (EVar "shape")) (EVar "origin")) (EVar "entry")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "reg"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "wait") (EVar "name")) (EApp (EApp (EVar "Waiting") (EApp (EVar "Some") (EVar "shape"))) (EVar "origin"))) (EVar "reg"))))))))
(DTypeSig true "checkRef" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "checkRef" ((PVar "sym") (PVar "origin") (PVar "reg0")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "symbolName") (EVar "sym"))) (DoLet false false (PVar "reg") (ERecordUpdate (EVar "reg0") ((fa "referenced" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "reg0") "referenced")))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "wait") (EVar "name")) (EApp (EApp (EVar "Waiting") (EVar "None")) (EVar "origin"))) (EVar "reg")))))))
(DTypeSig true "isReferenced" (TyFun (TyCon "String") (TyFun (TyCon "SymbolRegistry") (TyCon "Bool"))))
(DFunDef false "isReferenced" ((PVar "name") (PVar "reg")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "reg") "referenced")))
(DTypeSig true "retuneRegistry" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "retuneRegistry" ((PList) (PVar "reg")) (EVar "reg"))
(DFunDef false "retuneRegistry" ((PCons (PVar "name") (PVar "rest")) (PVar "reg")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PCon "Entry" (PVar "binding") (PVar "sym") (PCon "FuncProto" (PCon "TailCC") (PVar "ret") (PVar "ps") (PVar "attrs")) (PVar "at"))) () (EApp (EApp (EVar "retuneRegistry") (EVar "rest")) (ERecordUpdate (EVar "reg") ((fa "entries" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "Entry") (EVar "binding")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "FastCC")) (EVar "ret")) (EVar "ps")) (EVar "attrs"))) (EVar "at"))) (EFieldAccess (EVar "reg") "entries"))))))) (arm PWild () (EApp (EApp (EVar "retuneRegistry") (EVar "rest")) (EVar "reg")))))
(DTypeSig false "unwrappedAttribute" (TyCon "String"))
(DFunDef false "unwrappedAttribute" () (ELit (LString " sanitize_thread")))
(DTypeSig true "unwrapRegistry" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "unwrapRegistry" ((PVar "names") (PVar "reg0")) (ELetGroup ((lgb "unwrap" (clause ((PVar "reg") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PCon "Entry" (PVar "binding") (PVar "sym") (PCon "FuncProto" (PVar "convention") (PVar "ret") (PVar "ps") (PVar "attrs")) (PVar "at"))) () (EBlock (DoLet false false (PVar "proto") (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "convention")) (EVar "ret")) (EVar "ps")) (EBinOp "++" (EVar "attrs") (EVar "unwrappedAttribute")))) (DoExpr (ERecordUpdate (EVar "reg") ((fa "entries" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EApp (EVar "Entry") (EVar "binding")) (EVar "sym")) (EVar "proto")) (EVar "at"))) (EFieldAccess (EVar "reg") "entries")))))))) (arm PWild () (EVar "reg")))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "unwrap")) (EVar "reg0")) (EVar "names"))))
(DTypeSig true "registeredPrototype" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Prototype")))))
(DFunDef false "registeredPrototype" ((PVar "reg") (PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Entry" PWild PWild (PVar "proto") PWild)) (EVar "proto"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries"))))
(DTypeSig false "wait" (TyFun (TyCon "String") (TyFun (TyCon "Waiting") (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry")))))
(DFunDef false "wait" ((PVar "name") (PVar "w") (PVar "reg")) (EBlock (DoLet false false (PVar "earlier") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "waiting")))) (DoExpr (ERecordUpdate (EVar "reg") ((fa "waiting" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "w") (EVar "earlier"))) (EFieldAccess (EVar "reg") "waiting"))))))))
(DTypeSig true "excuseSymbol" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "excuseSymbol" ((PVar "sym") (PVar "reg")) (ERecordUpdate (EVar "reg") ((fa "excused" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "symbolName") (EVar "sym"))) (ELit LUnit)) (EFieldAccess (EVar "reg") "excused"))))))
(DTypeSig true "waitingNames" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "waitingNames" ((PVar "reg")) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "waiting")))
(DTypeSig true "unresolved" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDefect"))))
(DFunDef false "unresolved" ((PVar "reg")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unresolvedAt") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "waiting"))) (EMatch (EFieldAccess (EVar "reg") "scope") (arm (PCon "WholeModule") () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredOnly") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "entries")))) (arm (PCon "ModuleHalf") () (EListLit)))))
(DTypeSig false "unresolvedAt" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "unresolvedAt" ((PVar "reg") (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "reg") "excused")) (EListLit) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "waiting")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "calls")) () (EMatch (EApp (EVar "reverseL") (EVar "calls")) (arm (PList) () (EListLit)) (arm (PCons (PCon "Waiting" PWild (PVar "at")) PWild) () (EListLit (EApp (EApp (EVar "UndefinedReference") (EVar "name")) (EVar "at")))))))))
(DTypeSig false "declaredOnly" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "declaredOnly" ((PVar "reg") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PCon "Entry" (PCon "Declared") (PCon "Generated" PWild) PWild (PVar "at"))) () (EListLit (EApp (EApp (EVar "UndefinedReference") (EVar "name")) (EVar "at")))) (arm PWild () (EListLit))))
(DTypeSig true "prototypeText" (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyCon "String"))))
(DFunDef false "prototypeText" ((PVar "name") (PCon "FuncProto" (PVar "convention") (PVar "ret") (PVar "ps") (PVar "attrs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "callConventionText") (EVar "convention")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " @"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "paramText")) (EVar "ps"))))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "attrs"))) (ELit (LString ""))))
(DFunDef false "prototypeText" ((PVar "name") (PCon "DataProto" (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))
(DTypeSig false "paramText" (TyFun (TyCon "LlvmParam") (TyCon "String")))
(DFunDef false "paramText" ((PCon "LlvmParam" (PVar "t") (PLit (LString "")))) (EVar "t"))
(DFunDef false "paramText" ((PCon "LlvmParam" (PVar "t") (PVar "r"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))
(DTypeSig true "defectCode" (TyFun (TyCon "SymbolDefect") (TyCon "DiagCode")))
(DFunDef false "defectCode" ((PCon "DuplicateDefinition" PWild PWild PWild)) (EVar "EPhysDuplicate"))
(DFunDef false "defectCode" ((PCon "PrototypeConflict" PWild PWild PWild PWild PWild)) (EVar "EPhysShape"))
(DFunDef false "defectCode" ((PCon "ShapeMismatch" PWild PWild PWild PWild PWild)) (EVar "EPhysShape"))
(DFunDef false "defectCode" ((PCon "UndefinedReference" PWild PWild)) (EVar "EPhysUndefined"))
(DFunDef false "defectCode" ((PCon "UncheckedText" PWild PWild)) (EVar "EPhysUnchecked"))
(DTypeSig true "defectOrigin" (TyFun (TyCon "SymbolDefect") (TyCon "SymbolOrigin")))
(DFunDef false "defectOrigin" ((PCon "DuplicateDefinition" PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "PrototypeConflict" PWild PWild PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "ShapeMismatch" PWild PWild PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UndefinedReference" PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UncheckedText" PWild (PVar "at"))) (EVar "at"))
(DTypeSig true "defectMessage" (TyFun (TyCon "SymbolDefect") (TyCon "String")))
(DFunDef false "defectMessage" ((PCon "DuplicateDefinition" (PVar "name") (PVar "at") (PVar "first"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": the LLVM module would write `@"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` twice, here and in "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "first")))) (ELit (LString "; a module may declare or define a name once"))))
(DFunDef false "defectMessage" ((PCon "PrototypeConflict" (PVar "name") (PVar "proto") (PVar "first") (PVar "at") (PVar "earlier"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": `@"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is written here as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "proto")))) (ELit (LString "`, but "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "earlier")))) (ELit (LString " wrote it as `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "first")))) (ELit (LString "`"))))
(DFunDef false "defectMessage" ((PCon "ShapeMismatch" (PVar "name") (PVar "shape") (PVar "proto") (PVar "at") (PVar "declared"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": a call of `@"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has shape `"))) (EApp (EVar "$core.display") (EApp (EVar "shapeText") (EVar "shape")))) (ELit (LString "`, but "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "declared")))) (ELit (LString " gives it `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "proto")))) (ELit (LString "`"))))
(DFunDef false "defectMessage" ((PCon "UndefinedReference" (PVar "name") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": the LLVM module refers to `@"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, which nothing in it defines"))))
(DFunDef false "defectMessage" ((PCon "UncheckedText" (PVar "reason") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": LLVM text has no valid checked-call receipt ("))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ")"))))
(DTypeSig false "shapeText" (TyFun (TyCon "CallShape") (TyCon "String")))
(DFunDef false "shapeText" ((PCon "CallShape" (PVar "convention") (PVar "ret") (PVar "operands"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "callConventionText") (EVar "convention")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "operands")))) (ELit (LString ")"))))
(DData Public "SymbolLinkage" () ((variant "SymbolDeclared" (ConPos)) (variant "SymbolDefined" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SymbolLinkage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SymbolDeclared") (PCon "SymbolDeclared")) () (EVar "True")) (arm (PTuple (PCon "SymbolDefined") (PCon "SymbolDefined")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SymbolLinkage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SymbolDeclared") () (ELit (LString "SymbolDeclared"))) (arm (PCon "SymbolDefined") () (ELit (LString "SymbolDefined")))))))
(DData Public "SymbolDeclaration" () ((variant "SymbolDeclaration" (ConPos (TyCon "LlvmSymbol") (TyCon "Prototype") (TyCon "SymbolLinkage") (TyCon "SymbolOrigin")))) ())
(DImpl true "Eq" ((TyCon "SymbolDeclaration")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SymbolDeclaration" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "SymbolDeclaration" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "SymbolDeclaration")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SymbolDeclaration" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SymbolDeclaration ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))))))))
(DTypeSig true "declarations" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDeclaration"))))
(DFunDef false "declarations" ((PVar "reg")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declarationAt") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "entries"))))
(DTypeSig false "declarationAt" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDeclaration")))))
(DFunDef false "declarationAt" ((PVar "reg") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "Entry" (PVar "binding") (PVar "sym") (PVar "proto") (PVar "origin"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "SymbolDeclaration") (EVar "sym")) (EVar "proto")) (EMatch (EVar "binding") (arm (PCon "Declared") () (EVar "SymbolDeclared")) (arm (PCon "Defined") () (EVar "SymbolDefined")))) (EVar "origin"))))))
(DTypeSig true "isExcused" (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "SymbolRegistry") (TyCon "Bool"))))
(DFunDef false "isExcused" ((PVar "sym") (PVar "reg")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolName") (EVar "sym"))) (EFieldAccess (EVar "reg") "excused")))
(DTypeSig true "registryScope" (TyFun (TyCon "SymbolRegistry") (TyCon "ModuleScope")))
(DFunDef false "registryScope" ((PVar "reg")) (EFieldAccess (EVar "reg") "scope"))
