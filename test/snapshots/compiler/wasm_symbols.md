# META
source_lines=365
stages=DESUGAR,MARK
# SOURCE
-- The physical identities of one WasmGC module under emission: each function,
-- type, global, data segment and element-declared function reference the
-- emitter writes, the shape it was given, and the binding whose emission wrote
-- it.  A definition, call or reference that contradicts the registry is a
-- `SymbolDefect`, which the emitter returns to its driver instead of a module
-- text.
--
-- When an identity is judged depends on when its set is closed, not on its name.
-- Types, globals and the planned runtime helpers are declared before any body is
-- emitted, and a data segment when its literal is interned, so a use of an
-- undeclared global, type or segment is a defect at the use.  A function may be
-- called before it is defined (force functions and coded-trap helpers follow
-- every body), so a call to a function not yet defined waits: it is judged
-- against the definition when that arrives, and whatever still waits once the
-- module is complete is `unresolved`.  An element reference (`ref.func`) waits
-- the same way for the `(elem declare func …)` entry that makes it valid.
--
-- A WebAssembly module may not name one function, type, global or data segment
-- twice, so a second declaration or definition of an identity is a defect
-- whichever of the two declared it.  Only an element entry may repeat: the
-- element list is a set.

import support.diag_codes.{DiagCode(..)}
import support.ordmap.{
  OrdMap, omDelete, omEmpty, omHasKey, omInsert, omKeys, omLookup, omFromNames
}
import support.symbol_origin.{SymbolOrigin, bindingOf, placeOf}
import support.util.{reverseL}

-- A physical name, without its `$`.
public export data WasmSymbol =
  | WasmFunc String
  | WasmType String
  | WasmGlobal String
  | WasmData String
  | WasmElem String
  deriving (Eq, Debug)

-- What a declaration or definition says the identity is.  A function's shape is
-- the operand count a direct `call` must supply: written inline (`FuncParams`),
-- or through a declared function type (`FuncOfType`, the type and its count).  An
-- imported function's physical count comes from the host plan.
public export data WasmShape =
  | FuncParams Int
  | FuncOfType String Int
  | FuncImported Int
  | TypeDecl
  | GlobalDecl
  | DataDecl
  | ElemDecl
  deriving (Eq, Debug)

public export data SymbolDefect =
  | DuplicateDefinition WasmSymbol SymbolOrigin SymbolOrigin  -- the identity, where it was written again, where it was first written
  -- the function, its parameter count, the operands the call supplies, the
  -- call, the definition
  | ShapeMismatch String Int Int SymbolOrigin SymbolOrigin
  | NamedTypeShapeMismatch String String Int Int SymbolOrigin
  -- a function some call or `ref.func` names, or a global some access names,
  -- that nothing defined
  | UndefinedReference WasmSymbol SymbolOrigin
  -- the type, the identity whose declaration uses it, the use
  | UndeclaredType String String SymbolOrigin
  -- a function taken by `ref.func` that no element declaration lists
  | UndeclaredFuncRef String SymbolOrigin
  | UncheckedText String SymbolOrigin
  deriving (Eq, Debug)

data Entry = Entry WasmShape SymbolOrigin

-- a use still waiting for its identity: the operand count of a call, or None
-- for a reference
data Waiting = Waiting WasmSymbol (Option Int) SymbolOrigin

export data SymbolRegistry = SymbolRegistry {
  entries : OrdMap Entry,
  waiting : OrdMap (List Waiting),
  excused : OrdMap Unit,
  elems : List String,
}

export
emptyRegistry : SymbolRegistry
emptyRegistry = SymbolRegistry {
  entries = omEmpty,
  waiting = omEmpty,
  excused = omEmpty,
  elems = [],
}

-- One key space per identity kind: a function and a global may share a name.
symbolKey : WasmSymbol -> String
symbolKey (WasmFunc n) = "f:" ++ n
symbolKey (WasmType n) = "t:" ++ n
symbolKey (WasmGlobal n) = "g:" ++ n
symbolKey (WasmData n) = "d:" ++ n
symbolKey (WasmElem n) = "e:" ++ n

export
symbolName : WasmSymbol -> String
symbolName (WasmFunc n) = n
symbolName (WasmType n) = n
symbolName (WasmGlobal n) = n
symbolName (WasmData n) = n
symbolName (WasmElem n) = n

paramCount : WasmShape -> Option Int
paramCount (FuncImported n) = Some n
paramCount (FuncParams n) = Some n
paramCount (FuncOfType _ n) = Some n
paramCount _ = None

-- An identity the module receives rather than generates: an import, a type, a
-- global, or an element entry.
export
declareSymbol : WasmSymbol ->
  WasmShape ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
declareSymbol sym shape origin reg = admit sym shape origin reg

-- A function the emitter generates a body for.
export
defineSymbol : WasmSymbol ->
  WasmShape ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
defineSymbol sym shape origin reg = admit sym shape origin reg

admit : WasmSymbol ->
  WasmShape ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
admit (WasmElem n) _ origin reg =
  if omHasKey (symbolKey (WasmElem n)) reg.entries then
    Ok reg
  else
    settle (WasmElem n) (Entry ElemDecl origin) { reg | elems = n :: reg.elems }
admit sym shape origin reg = match omLookup (symbolKey sym) reg.entries
  Some (Entry _ first) => Err (DuplicateDefinition sym origin first)
  None => settle sym (Entry shape origin) reg

-- record [entry] for [sym], then judge every use that waited for it
settle : WasmSymbol ->
  Entry ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
settle sym entry reg =
  let key = symbolKey sym
  let reg2 = { reg |
    entries = omInsert key entry reg.entries,
    waiting = omDelete key reg.waiting,
  }
  match omLookup key reg.waiting
    None => Ok reg2
    Some uses => judgeWaiting entry (reverseL uses) reg2

judgeWaiting : Entry ->
  List Waiting ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
judgeWaiting entry xs0 reg = go xs0
  where
    go [] = Ok reg
    go ((Waiting sym operands at) :: rest) =
      match callDefect sym operands at entry
        Some d => Err d
        None => go rest

callDefect : WasmSymbol ->
  Option Int ->
  SymbolOrigin ->
  Entry ->
  Option SymbolDefect
callDefect sym operands at (Entry shape defined) = match (
  operands,
  paramCount shape,
)
  (Some n, Some m) =>
    if n == m then
      None
    else
      Some (ShapeMismatch (symbolName sym) m n at defined)
  _ => None

-- A direct call of a function, supplying [operands] operands.
export
checkCall : WasmSymbol ->
  Int ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
checkCall sym operands origin reg = match omLookup (symbolKey sym) reg.entries
  Some entry => match callDefect sym (Some operands) origin entry
    Some d => Err d
    None => Ok reg
  None => Ok (wait (Waiting sym (Some operands) origin) reg)

-- A use of an identity by name alone: a type use, a global access, a data
-- segment read, or a `ref.func` (whose function and element entry both have to
-- exist).
export
checkRef : WasmSymbol ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
checkRef (WasmType t) origin reg = checkTypeUse t t origin reg
checkRef (WasmGlobal g) origin reg = checkDeclared (WasmGlobal g) origin reg
checkRef (WasmData d) origin reg = checkDeclared (WasmData d) origin reg
checkRef sym origin reg =
  if omHasKey (symbolKey sym) reg.entries then
    Ok reg
  else
    Ok (wait (Waiting sym None origin) reg)

-- a use of an identity whose set closed before the use: it is there, or never
-- will be
checkDeclared : WasmSymbol ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
checkDeclared sym origin reg =
  if omHasKey (symbolKey sym) reg.entries then
    Ok reg
  else
    Err (UndefinedReference sym origin)

-- [user]'s declaration says `(type $<t>)`; the type section must declare it.
export
checkTypeUse : String ->
  String ->
  SymbolOrigin ->
  SymbolRegistry ->
  Result SymbolDefect SymbolRegistry
checkTypeUse t user origin reg =
  if omHasKey (symbolKey (WasmType t)) reg.entries then
    Ok reg
  else
    Err (UndeclaredType t user origin)

wait : Waiting -> SymbolRegistry -> SymbolRegistry
wait (w@(Waiting sym _ _)) reg =
  let key = symbolKey sym
  let earlier = optionOr [] (omLookup key reg.waiting)
  { reg | waiting = omInsert key (w :: earlier) reg.waiting }

-- [sym]'s definer recorded a gap instead of defining it, so a use of it is the
-- gap's to report, not the registry's.
export
excuseSymbol : WasmSymbol -> SymbolRegistry -> SymbolRegistry
excuseSymbol sym reg =
  { reg | excused = omInsert (symbolKey sym) () reg.excused }

-- Once the module is complete: one defect for each identity some use still
-- waits for, at its first use, in key order.
export
unresolved : SymbolRegistry -> List SymbolDefect
unresolved reg = flatMap (unresolvedAt reg) (omKeys reg.waiting)

export
unresolvedFunctions : List String -> SymbolRegistry -> List SymbolDefect
unresolvedFunctions names reg =
  let domain = omFromNames (map (n => symbolKey (WasmFunc n)) names) omEmpty
  flatMap
    (key => if omHasKey key domain then unresolvedAt reg key else [])
    (omKeys reg.waiting)

unresolvedAt : SymbolRegistry -> String -> List SymbolDefect
unresolvedAt reg key =
  if omHasKey key reg.excused then
    []
  else match omLookup key reg.waiting
    None => []
    Some uses => match reverseL uses
      [] => []
      (Waiting sym _ at) :: _ => [missingDefect sym at]

missingDefect : WasmSymbol -> SymbolOrigin -> SymbolDefect
missingDefect (WasmElem n) at = UndeclaredFuncRef n at
missingDefect sym at = UndefinedReference sym at

-- The element-declared functions, in the order they were first declared.
export
elemNames : SymbolRegistry -> List String
elemNames reg = reverseL reg.elems

-- ── rendering ───────────────────────────────────────────────────────────────

export
defectCode : SymbolDefect -> DiagCode
defectCode (DuplicateDefinition _ _ _) = EPhysDuplicate
defectCode (ShapeMismatch _ _ _ _ _) = EPhysShape
defectCode (NamedTypeShapeMismatch _ _ _ _ _) = EPhysShape
defectCode (UndefinedReference _ _) = EPhysUndefined
defectCode (UndeclaredType _ _ _) = EPhysUndeclaredType
defectCode (UndeclaredFuncRef _ _) = EPhysUndeclaredFuncref

defectCode (UncheckedText _ _) = EPhysUnchecked

-- The binding and position the defect is reported at.
export
defectOrigin : SymbolDefect -> SymbolOrigin
defectOrigin (DuplicateDefinition _ at _) = at
defectOrigin (ShapeMismatch _ _ _ at _) = at
defectOrigin (NamedTypeShapeMismatch _ _ _ _ at) = at
defectOrigin (UndefinedReference _ at) = at
defectOrigin (UndeclaredType _ _ at) = at
defectOrigin (UndeclaredFuncRef _ at) = at

defectOrigin (UncheckedText _ at) = at

export
defectMessage : SymbolDefect -> String
defectMessage (DuplicateDefinition sym at first) =
  "in \{bindingOf at}: the WebAssembly module would define \{describe sym} twice, here and in \{placeOf first}; a module may name it once"
defectMessage (ShapeMismatch f params operands at defined) =
  "in \{bindingOf at}: a call of function `$\{f}` supplies \{intToString operands} operand(s), but its definition in \{placeOf defined} takes \{intToString params}"
defectMessage (NamedTypeShapeMismatch f ty explicit named at) =
  "in \{bindingOf at}: function `$\{f}` declares \{intToString explicit} explicit parameter(s), but named type `$\{ty}` declares \{intToString named}"
defectMessage (UndefinedReference sym at) =
  "in \{bindingOf at}: the WebAssembly module refers to \{describe sym}, which nothing in it defines"
defectMessage (UndeclaredType t user at) =
  "in \{bindingOf at}: `$\{user}` is declared with type `$\{t}`, which this module's type section does not declare"
defectMessage (UndeclaredFuncRef f at) =
  "in \{bindingOf at}: `ref.func $\{f}` names a function no element declaration lists"

defectMessage (UncheckedText reason at) =
  "in \{bindingOf at}: WebAssembly text has no valid checked-call receipt (\{reason})"

describe : WasmSymbol -> String
describe (WasmFunc n) = "function `$\{n}`"
describe (WasmType n) = "type `$\{n}`"
describe (WasmGlobal n) = "global `$\{n}`"
describe (WasmData n) = "data segment `$\{n}`"
describe (WasmElem n) = "element entry `$\{n}`"

public export data SymbolDeclaration =
  SymbolDeclaration WasmSymbol WasmShape SymbolOrigin
  deriving (Eq, Debug)

export
declarations : SymbolRegistry -> List SymbolDeclaration
-- Each target has a nominal declaration inventory and registry entry type.
-- lint-disable-next-line rule-duplicate-body
declarations reg = flatMap (declarationAt reg) (omKeys reg.entries)

declarationAt : SymbolRegistry -> String -> List SymbolDeclaration
declarationAt reg key = match omLookup key reg.entries
  None => []
  Some (Entry shape origin) =>
    let name = stringSlice 2 (stringLength key) key
    let sym = match stringSlice 0 2 key
      "f:" => WasmFunc name
      "t:" => WasmType name
      "g:" => WasmGlobal name
      "d:" => WasmData name
      _ => WasmElem name
    [SymbolDeclaration sym shape origin]

export
isExcused : WasmSymbol -> SymbolRegistry -> Bool
isExcused sym reg = omHasKey (symbolKey sym) reg.excused
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" false) (mem "bindingOf" false) (mem "placeOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "WasmSymbol" () ((variant "WasmFunc" (ConPos (TyCon "String"))) (variant "WasmType" (ConPos (TyCon "String"))) (variant "WasmGlobal" (ConPos (TyCon "String"))) (variant "WasmData" (ConPos (TyCon "String"))) (variant "WasmElem" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "WasmSymbol")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "WasmFunc" (PVar "$der$a0")) (PCon "WasmFunc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WasmType" (PVar "$der$a0")) (PCon "WasmType" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WasmGlobal" (PVar "$der$a0")) (PCon "WasmGlobal" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WasmData" (PVar "$der$a0")) (PCon "WasmData" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WasmElem" (PVar "$der$a0")) (PCon "WasmElem" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WasmSymbol")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "WasmFunc" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmFunc ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WasmType" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WasmGlobal" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmGlobal ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WasmData" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmData ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WasmElem" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmElem ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "WasmShape" () ((variant "FuncParams" (ConPos (TyCon "Int"))) (variant "FuncOfType" (ConPos (TyCon "String") (TyCon "Int"))) (variant "FuncImported" (ConPos (TyCon "Int"))) (variant "TypeDecl" (ConPos)) (variant "GlobalDecl" (ConPos)) (variant "DataDecl" (ConPos)) (variant "ElemDecl" (ConPos))) ())
(DImpl true "Eq" ((TyCon "WasmShape")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FuncParams" (PVar "$der$a0")) (PCon "FuncParams" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "FuncOfType" (PVar "$der$a0") (PVar "$der$a1")) (PCon "FuncOfType" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "FuncImported" (PVar "$der$a0")) (PCon "FuncImported" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TypeDecl") (PCon "TypeDecl")) () (EVar "True")) (arm (PTuple (PCon "GlobalDecl") (PCon "GlobalDecl")) () (EVar "True")) (arm (PTuple (PCon "DataDecl") (PCon "DataDecl")) () (EVar "True")) (arm (PTuple (PCon "ElemDecl") (PCon "ElemDecl")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WasmShape")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "FuncParams" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "FuncParams ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "FuncOfType" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FuncOfType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "FuncImported" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "FuncImported ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TypeDecl") () (ELit (LString "TypeDecl"))) (arm (PCon "GlobalDecl") () (ELit (LString "GlobalDecl"))) (arm (PCon "DataDecl") () (ELit (LString "DataDecl"))) (arm (PCon "ElemDecl") () (ELit (LString "ElemDecl")))))))
(DData Public "SymbolDefect" () ((variant "DuplicateDefinition" (ConPos (TyCon "WasmSymbol") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "ShapeMismatch" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "NamedTypeShapeMismatch" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "SymbolOrigin"))) (variant "UndefinedReference" (ConPos (TyCon "WasmSymbol") (TyCon "SymbolOrigin"))) (variant "UndeclaredType" (ConPos (TyCon "String") (TyCon "String") (TyCon "SymbolOrigin"))) (variant "UndeclaredFuncRef" (ConPos (TyCon "String") (TyCon "SymbolOrigin"))) (variant "UncheckedText" (ConPos (TyCon "String") (TyCon "SymbolOrigin")))) ())
(DImpl true "Eq" ((TyCon "SymbolDefect")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DuplicateDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "DuplicateDefinition" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "ShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "ShapeMismatch" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "NamedTypeShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "NamedTypeShapeMismatch" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "UndefinedReference" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UndefinedReference" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "UndeclaredType" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "UndeclaredType" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "UndeclaredFuncRef" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UndeclaredFuncRef" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "UncheckedText" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UncheckedText" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SymbolDefect")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DuplicateDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "ShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ShapeMismatch ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "NamedTypeShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NamedTypeShapeMismatch ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "UndefinedReference" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UndefinedReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "UndeclaredType" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UndeclaredType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "UndeclaredFuncRef" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UndeclaredFuncRef ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "UncheckedText" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UncheckedText ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Private "Entry" () ((variant "Entry" (ConPos (TyCon "WasmShape") (TyCon "SymbolOrigin")))) ())
(DData Private "Waiting" () ((variant "Waiting" (ConPos (TyCon "WasmSymbol") (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "SymbolOrigin")))) ())
(DData Abstract "SymbolRegistry" () ((variant "SymbolRegistry" (ConNamed (field "entries" (TyApp (TyCon "OrdMap") (TyCon "Entry"))) (field "waiting" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Waiting")))) (field "excused" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "elems" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "emptyRegistry" (TyCon "SymbolRegistry"))
(DFunDef false "emptyRegistry" () (ERecordCreate "SymbolRegistry" ((fa "entries" (EVar "omEmpty")) (fa "waiting" (EVar "omEmpty")) (fa "excused" (EVar "omEmpty")) (fa "elems" (EListLit)))))
(DTypeSig false "symbolKey" (TyFun (TyCon "WasmSymbol") (TyCon "String")))
(DFunDef false "symbolKey" ((PCon "WasmFunc" (PVar "n"))) (EBinOp "++" (ELit (LString "f:")) (EVar "n")))
(DFunDef false "symbolKey" ((PCon "WasmType" (PVar "n"))) (EBinOp "++" (ELit (LString "t:")) (EVar "n")))
(DFunDef false "symbolKey" ((PCon "WasmGlobal" (PVar "n"))) (EBinOp "++" (ELit (LString "g:")) (EVar "n")))
(DFunDef false "symbolKey" ((PCon "WasmData" (PVar "n"))) (EBinOp "++" (ELit (LString "d:")) (EVar "n")))
(DFunDef false "symbolKey" ((PCon "WasmElem" (PVar "n"))) (EBinOp "++" (ELit (LString "e:")) (EVar "n")))
(DTypeSig true "symbolName" (TyFun (TyCon "WasmSymbol") (TyCon "String")))
(DFunDef false "symbolName" ((PCon "WasmFunc" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "WasmType" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "WasmGlobal" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "WasmData" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "WasmElem" (PVar "n"))) (EVar "n"))
(DTypeSig false "paramCount" (TyFun (TyCon "WasmShape") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "paramCount" ((PCon "FuncImported" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "paramCount" ((PCon "FuncParams" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "paramCount" ((PCon "FuncOfType" PWild (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "paramCount" (PWild) (EVar "None"))
(DTypeSig true "declareSymbol" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "WasmShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "declareSymbol" ((PVar "sym") (PVar "shape") (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EVar "admit") (EVar "sym")) (EVar "shape")) (EVar "origin")) (EVar "reg")))
(DTypeSig true "defineSymbol" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "WasmShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "defineSymbol" ((PVar "sym") (PVar "shape") (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EVar "admit") (EVar "sym")) (EVar "shape")) (EVar "origin")) (EVar "reg")))
(DTypeSig false "admit" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "WasmShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "admit" ((PCon "WasmElem" (PVar "n")) PWild (PVar "origin") (PVar "reg")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EApp (EVar "WasmElem") (EVar "n")))) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EApp (EApp (EVar "settle") (EApp (EVar "WasmElem") (EVar "n"))) (EApp (EApp (EVar "Entry") (EVar "ElemDecl")) (EVar "origin"))) (ERecordUpdate (EVar "reg") ((fa "elems" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "reg") "elems"))))))))
(DFunDef false "admit" ((PVar "sym") (PVar "shape") (PVar "origin") (PVar "reg")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PCon "Entry" PWild (PVar "first"))) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "DuplicateDefinition") (EVar "sym")) (EVar "origin")) (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "settle") (EVar "sym")) (EApp (EApp (EVar "Entry") (EVar "shape")) (EVar "origin"))) (EVar "reg")))))
(DTypeSig false "settle" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "Entry") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "settle" ((PVar "sym") (PVar "entry") (PVar "reg")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "symbolKey") (EVar "sym"))) (DoLet false false (PVar "reg2") (ERecordUpdate (EVar "reg") ((fa "entries" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "entry")) (EFieldAccess (EVar "reg") "entries"))) (fa "waiting" (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EVar "reg") "waiting")))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "reg") "waiting")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "reg2"))) (arm (PCon "Some" (PVar "uses")) () (EApp (EApp (EApp (EVar "judgeWaiting") (EVar "entry")) (EApp (EVar "reverseL") (EVar "uses"))) (EVar "reg2")))))))
(DTypeSig false "judgeWaiting" (TyFun (TyCon "Entry") (TyFun (TyApp (TyCon "List") (TyCon "Waiting")) (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "judgeWaiting" ((PVar "entry") (PVar "xs0") (PVar "reg")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EVar "reg"))) (clause ((PCons (PCon "Waiting" (PVar "sym") (PVar "operands") (PVar "at")) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "callDefect") (EVar "sym")) (EVar "operands")) (EVar "at")) (EVar "entry")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "callDefect" (TyFun (TyCon "WasmSymbol") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyCon "SymbolDefect")))))))
(DFunDef false "callDefect" ((PVar "sym") (PVar "operands") (PVar "at") (PCon "Entry" (PVar "shape") (PVar "defined"))) (EMatch (ETuple (EVar "operands") (EApp (EVar "paramCount") (EVar "shape"))) (arm (PTuple (PCon "Some" (PVar "n")) (PCon "Some" (PVar "m"))) () (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "ShapeMismatch") (EApp (EVar "symbolName") (EVar "sym"))) (EVar "m")) (EVar "n")) (EVar "at")) (EVar "defined"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "checkCall" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "Int") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "checkCall" ((PVar "sym") (PVar "operands") (PVar "origin") (PVar "reg")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PVar "entry")) () (EMatch (EApp (EApp (EApp (EApp (EVar "callDefect") (EVar "sym")) (EApp (EVar "Some") (EVar "operands"))) (EVar "origin")) (EVar "entry")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "reg"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EVar "wait") (EApp (EApp (EApp (EVar "Waiting") (EVar "sym")) (EApp (EVar "Some") (EVar "operands"))) (EVar "origin"))) (EVar "reg"))))))
(DTypeSig true "checkRef" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "checkRef" ((PCon "WasmType" (PVar "t")) (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EVar "checkTypeUse") (EVar "t")) (EVar "t")) (EVar "origin")) (EVar "reg")))
(DFunDef false "checkRef" ((PCon "WasmGlobal" (PVar "g")) (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EVar "checkDeclared") (EApp (EVar "WasmGlobal") (EVar "g"))) (EVar "origin")) (EVar "reg")))
(DFunDef false "checkRef" ((PCon "WasmData" (PVar "d")) (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EVar "checkDeclared") (EApp (EVar "WasmData") (EVar "d"))) (EVar "origin")) (EVar "reg")))
(DFunDef false "checkRef" ((PVar "sym") (PVar "origin") (PVar "reg")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Ok") (EApp (EApp (EVar "wait") (EApp (EApp (EApp (EVar "Waiting") (EVar "sym")) (EVar "None")) (EVar "origin"))) (EVar "reg")))))
(DTypeSig false "checkDeclared" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "checkDeclared" ((PVar "sym") (PVar "origin") (PVar "reg")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EVar "sym")) (EVar "origin")))))
(DTypeSig true "checkTypeUse" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "checkTypeUse" ((PVar "t") (PVar "user") (PVar "origin") (PVar "reg")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EApp (EVar "WasmType") (EVar "t")))) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "UndeclaredType") (EVar "t")) (EVar "user")) (EVar "origin")))))
(DTypeSig false "wait" (TyFun (TyCon "Waiting") (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "wait" ((PAs "w" (PCon "Waiting" (PVar "sym") PWild PWild)) (PVar "reg")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "symbolKey") (EVar "sym"))) (DoLet false false (PVar "earlier") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "reg") "waiting")))) (DoExpr (ERecordUpdate (EVar "reg") ((fa "waiting" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "w") (EVar "earlier"))) (EFieldAccess (EVar "reg") "waiting"))))))))
(DTypeSig true "excuseSymbol" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "excuseSymbol" ((PVar "sym") (PVar "reg")) (ERecordUpdate (EVar "reg") ((fa "excused" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "symbolKey") (EVar "sym"))) (ELit LUnit)) (EFieldAccess (EVar "reg") "excused"))))))
(DTypeSig true "unresolved" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDefect"))))
(DFunDef false "unresolved" ((PVar "reg")) (EApp (EApp (EVar "flatMap") (EApp (EVar "unresolvedAt") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "waiting"))))
(DTypeSig true "unresolvedFunctions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "unresolvedFunctions" ((PVar "names") (PVar "reg")) (EBlock (DoLet false false (PVar "domain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "symbolKey") (EApp (EVar "WasmFunc") (EVar "n"))))) (EVar "names"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "domain")) (EApp (EApp (EVar "unresolvedAt") (EVar "reg")) (EVar "key")) (EListLit)))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "waiting"))))))
(DTypeSig false "unresolvedAt" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "unresolvedAt" ((PVar "reg") (PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EVar "reg") "excused")) (EListLit) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "reg") "waiting")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "uses")) () (EMatch (EApp (EVar "reverseL") (EVar "uses")) (arm (PList) () (EListLit)) (arm (PCons (PCon "Waiting" (PVar "sym") PWild (PVar "at")) PWild) () (EListLit (EApp (EApp (EVar "missingDefect") (EVar "sym")) (EVar "at")))))))))
(DTypeSig false "missingDefect" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolOrigin") (TyCon "SymbolDefect"))))
(DFunDef false "missingDefect" ((PCon "WasmElem" (PVar "n")) (PVar "at")) (EApp (EApp (EVar "UndeclaredFuncRef") (EVar "n")) (EVar "at")))
(DFunDef false "missingDefect" ((PVar "sym") (PVar "at")) (EApp (EApp (EVar "UndefinedReference") (EVar "sym")) (EVar "at")))
(DTypeSig true "elemNames" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "elemNames" ((PVar "reg")) (EApp (EVar "reverseL") (EFieldAccess (EVar "reg") "elems")))
(DTypeSig true "defectCode" (TyFun (TyCon "SymbolDefect") (TyCon "DiagCode")))
(DFunDef false "defectCode" ((PCon "DuplicateDefinition" PWild PWild PWild)) (EVar "EPhysDuplicate"))
(DFunDef false "defectCode" ((PCon "ShapeMismatch" PWild PWild PWild PWild PWild)) (EVar "EPhysShape"))
(DFunDef false "defectCode" ((PCon "NamedTypeShapeMismatch" PWild PWild PWild PWild PWild)) (EVar "EPhysShape"))
(DFunDef false "defectCode" ((PCon "UndefinedReference" PWild PWild)) (EVar "EPhysUndefined"))
(DFunDef false "defectCode" ((PCon "UndeclaredType" PWild PWild PWild)) (EVar "EPhysUndeclaredType"))
(DFunDef false "defectCode" ((PCon "UndeclaredFuncRef" PWild PWild)) (EVar "EPhysUndeclaredFuncref"))
(DFunDef false "defectCode" ((PCon "UncheckedText" PWild PWild)) (EVar "EPhysUnchecked"))
(DTypeSig true "defectOrigin" (TyFun (TyCon "SymbolDefect") (TyCon "SymbolOrigin")))
(DFunDef false "defectOrigin" ((PCon "DuplicateDefinition" PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "ShapeMismatch" PWild PWild PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "NamedTypeShapeMismatch" PWild PWild PWild PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UndefinedReference" PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UndeclaredType" PWild PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UndeclaredFuncRef" PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UncheckedText" PWild (PVar "at"))) (EVar "at"))
(DTypeSig true "defectMessage" (TyFun (TyCon "SymbolDefect") (TyCon "String")))
(DFunDef false "defectMessage" ((PCon "DuplicateDefinition" (PVar "sym") (PVar "at") (PVar "first"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": the WebAssembly module would define "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "sym")))) (ELit (LString " twice, here and in "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "first")))) (ELit (LString "; a module may name it once"))))
(DFunDef false "defectMessage" ((PCon "ShapeMismatch" (PVar "f") (PVar "params") (PVar "operands") (PVar "at") (PVar "defined"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": a call of function `$"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` supplies "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "operands")))) (ELit (LString " operand(s), but its definition in "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "defined")))) (ELit (LString " takes "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "params")))) (ELit (LString ""))))
(DFunDef false "defectMessage" ((PCon "NamedTypeShapeMismatch" (PVar "f") (PVar "ty") (PVar "explicit") (PVar "named") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": function `$"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` declares "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "explicit")))) (ELit (LString " explicit parameter(s), but named type `$"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "` declares "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "named")))) (ELit (LString ""))))
(DFunDef false "defectMessage" ((PCon "UndefinedReference" (PVar "sym") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": the WebAssembly module refers to "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "sym")))) (ELit (LString ", which nothing in it defines"))))
(DFunDef false "defectMessage" ((PCon "UndeclaredType" (PVar "t") (PVar "user") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": `$"))) (EApp (EVar "$core.display") (EVar "user"))) (ELit (LString "` is declared with type `$"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which this module's type section does not declare"))))
(DFunDef false "defectMessage" ((PCon "UndeclaredFuncRef" (PVar "f") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": `ref.func $"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` names a function no element declaration lists"))))
(DFunDef false "defectMessage" ((PCon "UncheckedText" (PVar "reason") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": WebAssembly text has no valid checked-call receipt ("))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ")"))))
(DTypeSig false "describe" (TyFun (TyCon "WasmSymbol") (TyCon "String")))
(DFunDef false "describe" ((PCon "WasmFunc" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "function `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "describe" ((PCon "WasmType" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "type `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "describe" ((PCon "WasmGlobal" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "global `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "describe" ((PCon "WasmData" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "data segment `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "describe" ((PCon "WasmElem" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "element entry `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DData Public "SymbolDeclaration" () ((variant "SymbolDeclaration" (ConPos (TyCon "WasmSymbol") (TyCon "WasmShape") (TyCon "SymbolOrigin")))) ())
(DImpl true "Eq" ((TyCon "SymbolDeclaration")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SymbolDeclaration" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "SymbolDeclaration" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "SymbolDeclaration")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SymbolDeclaration" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SymbolDeclaration ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DTypeSig true "declarations" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDeclaration"))))
(DFunDef false "declarations" ((PVar "reg")) (EApp (EApp (EVar "flatMap") (EApp (EVar "declarationAt") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "entries"))))
(DTypeSig false "declarationAt" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDeclaration")))))
(DFunDef false "declarationAt" ((PVar "reg") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "Entry" (PVar "shape") (PVar "origin"))) () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "key"))) (EVar "key"))) (DoLet false false (PVar "sym") (EMatch (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 2))) (EVar "key")) (arm (PLit (LString "f:")) () (EApp (EVar "WasmFunc") (EVar "name"))) (arm (PLit (LString "t:")) () (EApp (EVar "WasmType") (EVar "name"))) (arm (PLit (LString "g:")) () (EApp (EVar "WasmGlobal") (EVar "name"))) (arm (PLit (LString "d:")) () (EApp (EVar "WasmData") (EVar "name"))) (arm PWild () (EApp (EVar "WasmElem") (EVar "name"))))) (DoExpr (EListLit (EApp (EApp (EApp (EVar "SymbolDeclaration") (EVar "sym")) (EVar "shape")) (EVar "origin"))))))))
(DTypeSig true "isExcused" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolRegistry") (TyCon "Bool"))))
(DFunDef false "isExcused" ((PVar "sym") (PVar "reg")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "excused")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" false) (mem "bindingOf" false) (mem "placeOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "WasmSymbol" () ((variant "WasmFunc" (ConPos (TyCon "String"))) (variant "WasmType" (ConPos (TyCon "String"))) (variant "WasmGlobal" (ConPos (TyCon "String"))) (variant "WasmData" (ConPos (TyCon "String"))) (variant "WasmElem" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "WasmSymbol")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "WasmFunc" (PVar "$der$a0")) (PCon "WasmFunc" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WasmType" (PVar "$der$a0")) (PCon "WasmType" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WasmGlobal" (PVar "$der$a0")) (PCon "WasmGlobal" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WasmData" (PVar "$der$a0")) (PCon "WasmData" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WasmElem" (PVar "$der$a0")) (PCon "WasmElem" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WasmSymbol")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "WasmFunc" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmFunc ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WasmType" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WasmGlobal" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmGlobal ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WasmData" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmData ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WasmElem" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WasmElem ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "WasmShape" () ((variant "FuncParams" (ConPos (TyCon "Int"))) (variant "FuncOfType" (ConPos (TyCon "String") (TyCon "Int"))) (variant "FuncImported" (ConPos (TyCon "Int"))) (variant "TypeDecl" (ConPos)) (variant "GlobalDecl" (ConPos)) (variant "DataDecl" (ConPos)) (variant "ElemDecl" (ConPos))) ())
(DImpl true "Eq" ((TyCon "WasmShape")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FuncParams" (PVar "$der$a0")) (PCon "FuncParams" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "FuncOfType" (PVar "$der$a0") (PVar "$der$a1")) (PCon "FuncOfType" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "FuncImported" (PVar "$der$a0")) (PCon "FuncImported" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TypeDecl") (PCon "TypeDecl")) () (EVar "True")) (arm (PTuple (PCon "GlobalDecl") (PCon "GlobalDecl")) () (EVar "True")) (arm (PTuple (PCon "DataDecl") (PCon "DataDecl")) () (EVar "True")) (arm (PTuple (PCon "ElemDecl") (PCon "ElemDecl")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WasmShape")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "FuncParams" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "FuncParams ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "FuncOfType" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FuncOfType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "FuncImported" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "FuncImported ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TypeDecl") () (ELit (LString "TypeDecl"))) (arm (PCon "GlobalDecl") () (ELit (LString "GlobalDecl"))) (arm (PCon "DataDecl") () (ELit (LString "DataDecl"))) (arm (PCon "ElemDecl") () (ELit (LString "ElemDecl")))))))
(DData Public "SymbolDefect" () ((variant "DuplicateDefinition" (ConPos (TyCon "WasmSymbol") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "ShapeMismatch" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))) (variant "NamedTypeShapeMismatch" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "SymbolOrigin"))) (variant "UndefinedReference" (ConPos (TyCon "WasmSymbol") (TyCon "SymbolOrigin"))) (variant "UndeclaredType" (ConPos (TyCon "String") (TyCon "String") (TyCon "SymbolOrigin"))) (variant "UndeclaredFuncRef" (ConPos (TyCon "String") (TyCon "SymbolOrigin"))) (variant "UncheckedText" (ConPos (TyCon "String") (TyCon "SymbolOrigin")))) ())
(DImpl true "Eq" ((TyCon "SymbolDefect")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DuplicateDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "DuplicateDefinition" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "ShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "ShapeMismatch" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "NamedTypeShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "NamedTypeShapeMismatch" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "UndefinedReference" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UndefinedReference" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "UndeclaredType" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "UndeclaredType" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "UndeclaredFuncRef" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UndeclaredFuncRef" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "UncheckedText" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UncheckedText" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SymbolDefect")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DuplicateDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "ShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ShapeMismatch ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "NamedTypeShapeMismatch" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NamedTypeShapeMismatch ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "UndefinedReference" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UndefinedReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "UndeclaredType" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UndeclaredType ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "UndeclaredFuncRef" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UndeclaredFuncRef ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "UncheckedText" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UncheckedText ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Private "Entry" () ((variant "Entry" (ConPos (TyCon "WasmShape") (TyCon "SymbolOrigin")))) ())
(DData Private "Waiting" () ((variant "Waiting" (ConPos (TyCon "WasmSymbol") (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "SymbolOrigin")))) ())
(DData Abstract "SymbolRegistry" () ((variant "SymbolRegistry" (ConNamed (field "entries" (TyApp (TyCon "OrdMap") (TyCon "Entry"))) (field "waiting" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Waiting")))) (field "excused" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "elems" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "emptyRegistry" (TyCon "SymbolRegistry"))
(DFunDef false "emptyRegistry" () (ERecordCreate "SymbolRegistry" ((fa "entries" (EVar "omEmpty")) (fa "waiting" (EVar "omEmpty")) (fa "excused" (EVar "omEmpty")) (fa "elems" (EListLit)))))
(DTypeSig false "symbolKey" (TyFun (TyCon "WasmSymbol") (TyCon "String")))
(DFunDef false "symbolKey" ((PCon "WasmFunc" (PVar "n"))) (EBinOp "++" (ELit (LString "f:")) (EVar "n")))
(DFunDef false "symbolKey" ((PCon "WasmType" (PVar "n"))) (EBinOp "++" (ELit (LString "t:")) (EVar "n")))
(DFunDef false "symbolKey" ((PCon "WasmGlobal" (PVar "n"))) (EBinOp "++" (ELit (LString "g:")) (EVar "n")))
(DFunDef false "symbolKey" ((PCon "WasmData" (PVar "n"))) (EBinOp "++" (ELit (LString "d:")) (EVar "n")))
(DFunDef false "symbolKey" ((PCon "WasmElem" (PVar "n"))) (EBinOp "++" (ELit (LString "e:")) (EVar "n")))
(DTypeSig true "symbolName" (TyFun (TyCon "WasmSymbol") (TyCon "String")))
(DFunDef false "symbolName" ((PCon "WasmFunc" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "WasmType" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "WasmGlobal" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "WasmData" (PVar "n"))) (EVar "n"))
(DFunDef false "symbolName" ((PCon "WasmElem" (PVar "n"))) (EVar "n"))
(DTypeSig false "paramCount" (TyFun (TyCon "WasmShape") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "paramCount" ((PCon "FuncImported" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "paramCount" ((PCon "FuncParams" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "paramCount" ((PCon "FuncOfType" PWild (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "paramCount" (PWild) (EVar "None"))
(DTypeSig true "declareSymbol" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "WasmShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "declareSymbol" ((PVar "sym") (PVar "shape") (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EVar "admit") (EVar "sym")) (EVar "shape")) (EVar "origin")) (EVar "reg")))
(DTypeSig true "defineSymbol" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "WasmShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "defineSymbol" ((PVar "sym") (PVar "shape") (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EVar "admit") (EVar "sym")) (EVar "shape")) (EVar "origin")) (EVar "reg")))
(DTypeSig false "admit" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "WasmShape") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "admit" ((PCon "WasmElem" (PVar "n")) PWild (PVar "origin") (PVar "reg")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EApp (EVar "WasmElem") (EVar "n")))) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EApp (EApp (EVar "settle") (EApp (EVar "WasmElem") (EVar "n"))) (EApp (EApp (EVar "Entry") (EVar "ElemDecl")) (EVar "origin"))) (ERecordUpdate (EVar "reg") ((fa "elems" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "reg") "elems"))))))))
(DFunDef false "admit" ((PVar "sym") (PVar "shape") (PVar "origin") (PVar "reg")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PCon "Entry" PWild (PVar "first"))) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "DuplicateDefinition") (EVar "sym")) (EVar "origin")) (EVar "first")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "settle") (EVar "sym")) (EApp (EApp (EVar "Entry") (EVar "shape")) (EVar "origin"))) (EVar "reg")))))
(DTypeSig false "settle" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "Entry") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "settle" ((PVar "sym") (PVar "entry") (PVar "reg")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "symbolKey") (EVar "sym"))) (DoLet false false (PVar "reg2") (ERecordUpdate (EVar "reg") ((fa "entries" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "entry")) (EFieldAccess (EVar "reg") "entries"))) (fa "waiting" (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EVar "reg") "waiting")))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "reg") "waiting")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "reg2"))) (arm (PCon "Some" (PVar "uses")) () (EApp (EApp (EApp (EVar "judgeWaiting") (EVar "entry")) (EApp (EVar "reverseL") (EVar "uses"))) (EVar "reg2")))))))
(DTypeSig false "judgeWaiting" (TyFun (TyCon "Entry") (TyFun (TyApp (TyCon "List") (TyCon "Waiting")) (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "judgeWaiting" ((PVar "entry") (PVar "xs0") (PVar "reg")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EVar "reg"))) (clause ((PCons (PCon "Waiting" (PVar "sym") (PVar "operands") (PVar "at")) (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "callDefect") (EVar "sym")) (EVar "operands")) (EVar "at")) (EVar "entry")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "callDefect" (TyFun (TyCon "WasmSymbol") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "Entry") (TyApp (TyCon "Option") (TyCon "SymbolDefect")))))))
(DFunDef false "callDefect" ((PVar "sym") (PVar "operands") (PVar "at") (PCon "Entry" (PVar "shape") (PVar "defined"))) (EMatch (ETuple (EVar "operands") (EApp (EVar "paramCount") (EVar "shape"))) (arm (PTuple (PCon "Some" (PVar "n")) (PCon "Some" (PVar "m"))) () (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "ShapeMismatch") (EApp (EVar "symbolName") (EVar "sym"))) (EVar "m")) (EVar "n")) (EVar "at")) (EVar "defined"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "checkCall" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "Int") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "checkCall" ((PVar "sym") (PVar "operands") (PVar "origin") (PVar "reg")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "Some" (PVar "entry")) () (EMatch (EApp (EApp (EApp (EApp (EVar "callDefect") (EVar "sym")) (EApp (EVar "Some") (EVar "operands"))) (EVar "origin")) (EVar "entry")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "reg"))))) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EApp (EVar "wait") (EApp (EApp (EApp (EVar "Waiting") (EVar "sym")) (EApp (EVar "Some") (EVar "operands"))) (EVar "origin"))) (EVar "reg"))))))
(DTypeSig true "checkRef" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "checkRef" ((PCon "WasmType" (PVar "t")) (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EApp (EVar "checkTypeUse") (EVar "t")) (EVar "t")) (EVar "origin")) (EVar "reg")))
(DFunDef false "checkRef" ((PCon "WasmGlobal" (PVar "g")) (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EVar "checkDeclared") (EApp (EVar "WasmGlobal") (EVar "g"))) (EVar "origin")) (EVar "reg")))
(DFunDef false "checkRef" ((PCon "WasmData" (PVar "d")) (PVar "origin") (PVar "reg")) (EApp (EApp (EApp (EVar "checkDeclared") (EApp (EVar "WasmData") (EVar "d"))) (EVar "origin")) (EVar "reg")))
(DFunDef false "checkRef" ((PVar "sym") (PVar "origin") (PVar "reg")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Ok") (EApp (EApp (EVar "wait") (EApp (EApp (EApp (EVar "Waiting") (EVar "sym")) (EVar "None")) (EVar "origin"))) (EVar "reg")))))
(DTypeSig false "checkDeclared" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry"))))))
(DFunDef false "checkDeclared" ((PVar "sym") (PVar "origin") (PVar "reg")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EVar "sym")) (EVar "origin")))))
(DTypeSig true "checkTypeUse" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "SymbolRegistry") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "SymbolRegistry")))))))
(DFunDef false "checkTypeUse" ((PVar "t") (PVar "user") (PVar "origin") (PVar "reg")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EApp (EVar "WasmType") (EVar "t")))) (EFieldAccess (EVar "reg") "entries")) (EApp (EVar "Ok") (EVar "reg")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "UndeclaredType") (EVar "t")) (EVar "user")) (EVar "origin")))))
(DTypeSig false "wait" (TyFun (TyCon "Waiting") (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "wait" ((PAs "w" (PCon "Waiting" (PVar "sym") PWild PWild)) (PVar "reg")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "symbolKey") (EVar "sym"))) (DoLet false false (PVar "earlier") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "reg") "waiting")))) (DoExpr (ERecordUpdate (EVar "reg") ((fa "waiting" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "w") (EVar "earlier"))) (EFieldAccess (EVar "reg") "waiting"))))))))
(DTypeSig true "excuseSymbol" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry"))))
(DFunDef false "excuseSymbol" ((PVar "sym") (PVar "reg")) (ERecordUpdate (EVar "reg") ((fa "excused" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "symbolKey") (EVar "sym"))) (ELit LUnit)) (EFieldAccess (EVar "reg") "excused"))))))
(DTypeSig true "unresolved" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDefect"))))
(DFunDef false "unresolved" ((PVar "reg")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unresolvedAt") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "waiting"))))
(DTypeSig true "unresolvedFunctions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "unresolvedFunctions" ((PVar "names") (PVar "reg")) (EBlock (DoLet false false (PVar "domain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "symbolKey") (EApp (EVar "WasmFunc") (EVar "n"))))) (EVar "names"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "domain")) (EApp (EApp (EVar "unresolvedAt") (EVar "reg")) (EVar "key")) (EListLit)))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "waiting"))))))
(DTypeSig false "unresolvedAt" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDefect")))))
(DFunDef false "unresolvedAt" ((PVar "reg") (PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EVar "reg") "excused")) (EListLit) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "reg") "waiting")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "uses")) () (EMatch (EApp (EVar "reverseL") (EVar "uses")) (arm (PList) () (EListLit)) (arm (PCons (PCon "Waiting" (PVar "sym") PWild (PVar "at")) PWild) () (EListLit (EApp (EApp (EVar "missingDefect") (EVar "sym")) (EVar "at")))))))))
(DTypeSig false "missingDefect" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolOrigin") (TyCon "SymbolDefect"))))
(DFunDef false "missingDefect" ((PCon "WasmElem" (PVar "n")) (PVar "at")) (EApp (EApp (EVar "UndeclaredFuncRef") (EVar "n")) (EVar "at")))
(DFunDef false "missingDefect" ((PVar "sym") (PVar "at")) (EApp (EApp (EVar "UndefinedReference") (EVar "sym")) (EVar "at")))
(DTypeSig true "elemNames" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "elemNames" ((PVar "reg")) (EApp (EVar "reverseL") (EFieldAccess (EVar "reg") "elems")))
(DTypeSig true "defectCode" (TyFun (TyCon "SymbolDefect") (TyCon "DiagCode")))
(DFunDef false "defectCode" ((PCon "DuplicateDefinition" PWild PWild PWild)) (EVar "EPhysDuplicate"))
(DFunDef false "defectCode" ((PCon "ShapeMismatch" PWild PWild PWild PWild PWild)) (EVar "EPhysShape"))
(DFunDef false "defectCode" ((PCon "NamedTypeShapeMismatch" PWild PWild PWild PWild PWild)) (EVar "EPhysShape"))
(DFunDef false "defectCode" ((PCon "UndefinedReference" PWild PWild)) (EVar "EPhysUndefined"))
(DFunDef false "defectCode" ((PCon "UndeclaredType" PWild PWild PWild)) (EVar "EPhysUndeclaredType"))
(DFunDef false "defectCode" ((PCon "UndeclaredFuncRef" PWild PWild)) (EVar "EPhysUndeclaredFuncref"))
(DFunDef false "defectCode" ((PCon "UncheckedText" PWild PWild)) (EVar "EPhysUnchecked"))
(DTypeSig true "defectOrigin" (TyFun (TyCon "SymbolDefect") (TyCon "SymbolOrigin")))
(DFunDef false "defectOrigin" ((PCon "DuplicateDefinition" PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "ShapeMismatch" PWild PWild PWild (PVar "at") PWild)) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "NamedTypeShapeMismatch" PWild PWild PWild PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UndefinedReference" PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UndeclaredType" PWild PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UndeclaredFuncRef" PWild (PVar "at"))) (EVar "at"))
(DFunDef false "defectOrigin" ((PCon "UncheckedText" PWild (PVar "at"))) (EVar "at"))
(DTypeSig true "defectMessage" (TyFun (TyCon "SymbolDefect") (TyCon "String")))
(DFunDef false "defectMessage" ((PCon "DuplicateDefinition" (PVar "sym") (PVar "at") (PVar "first"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": the WebAssembly module would define "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "sym")))) (ELit (LString " twice, here and in "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "first")))) (ELit (LString "; a module may name it once"))))
(DFunDef false "defectMessage" ((PCon "ShapeMismatch" (PVar "f") (PVar "params") (PVar "operands") (PVar "at") (PVar "defined"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": a call of function `$"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` supplies "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "operands")))) (ELit (LString " operand(s), but its definition in "))) (EApp (EVar "$core.display") (EApp (EVar "placeOf") (EVar "defined")))) (ELit (LString " takes "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "params")))) (ELit (LString ""))))
(DFunDef false "defectMessage" ((PCon "NamedTypeShapeMismatch" (PVar "f") (PVar "ty") (PVar "explicit") (PVar "named") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": function `$"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` declares "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "explicit")))) (ELit (LString " explicit parameter(s), but named type `$"))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "` declares "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "named")))) (ELit (LString ""))))
(DFunDef false "defectMessage" ((PCon "UndefinedReference" (PVar "sym") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": the WebAssembly module refers to "))) (EApp (EVar "$core.display") (EApp (EVar "describe") (EVar "sym")))) (ELit (LString ", which nothing in it defines"))))
(DFunDef false "defectMessage" ((PCon "UndeclaredType" (PVar "t") (PVar "user") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": `$"))) (EApp (EVar "$core.display") (EVar "user"))) (ELit (LString "` is declared with type `$"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`, which this module's type section does not declare"))))
(DFunDef false "defectMessage" ((PCon "UndeclaredFuncRef" (PVar "f") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": `ref.func $"))) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString "` names a function no element declaration lists"))))
(DFunDef false "defectMessage" ((PCon "UncheckedText" (PVar "reason") (PVar "at"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EApp (EVar "bindingOf") (EVar "at")))) (ELit (LString ": WebAssembly text has no valid checked-call receipt ("))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ")"))))
(DTypeSig false "describe" (TyFun (TyCon "WasmSymbol") (TyCon "String")))
(DFunDef false "describe" ((PCon "WasmFunc" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "function `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "describe" ((PCon "WasmType" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "type `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "describe" ((PCon "WasmGlobal" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "global `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "describe" ((PCon "WasmData" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "data segment `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DFunDef false "describe" ((PCon "WasmElem" (PVar "n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "element entry `$")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))
(DData Public "SymbolDeclaration" () ((variant "SymbolDeclaration" (ConPos (TyCon "WasmSymbol") (TyCon "WasmShape") (TyCon "SymbolOrigin")))) ())
(DImpl true "Eq" ((TyCon "SymbolDeclaration")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SymbolDeclaration" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "SymbolDeclaration" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "SymbolDeclaration")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SymbolDeclaration" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SymbolDeclaration ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DTypeSig true "declarations" (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "List") (TyCon "SymbolDeclaration"))))
(DFunDef false "declarations" ((PVar "reg")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declarationAt") (EVar "reg"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "reg") "entries"))))
(DTypeSig false "declarationAt" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SymbolDeclaration")))))
(DFunDef false "declarationAt" ((PVar "reg") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "reg") "entries")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "Entry" (PVar "shape") (PVar "origin"))) () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "key"))) (EVar "key"))) (DoLet false false (PVar "sym") (EMatch (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 2))) (EVar "key")) (arm (PLit (LString "f:")) () (EApp (EVar "WasmFunc") (EVar "name"))) (arm (PLit (LString "t:")) () (EApp (EVar "WasmType") (EVar "name"))) (arm (PLit (LString "g:")) () (EApp (EVar "WasmGlobal") (EVar "name"))) (arm (PLit (LString "d:")) () (EApp (EVar "WasmData") (EVar "name"))) (arm PWild () (EApp (EVar "WasmElem") (EVar "name"))))) (DoExpr (EListLit (EApp (EApp (EApp (EVar "SymbolDeclaration") (EVar "sym")) (EVar "shape")) (EVar "origin"))))))))
(DTypeSig true "isExcused" (TyFun (TyCon "WasmSymbol") (TyFun (TyCon "SymbolRegistry") (TyCon "Bool"))))
(DFunDef false "isExcused" ((PVar "sym") (PVar "reg")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "symbolKey") (EVar "sym"))) (EFieldAccess (EVar "reg") "excused")))
