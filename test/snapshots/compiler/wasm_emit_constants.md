# META
source_lines=132
stages=DESUGAR,MARK
# SOURCE
-- Values known when the module is instantiated: closures without captures,
-- dictionaries and static data, each one immutable global.

import backend.wasm_symbol_names as WN
import backend.wasm_closures as WC
import support.ordmap.{omInsert, omLookup}
import support.util.{joinWith, reverseL, startsWith}
import backend.wasm_symbols.{
  WasmShape(..), WasmSymbol(..), checkRef, checkTypeUse, declareSymbol
}
import backend.wasm_emit_lines.{symNameW}
import backend.wasm_emit_state.{ConstCell(..), WasmEmit(..)}
import backend.wasm_emit_prog.{FnCtx(..), Prog(..), progEmit, progFnCtx}
import backend.wasm_emit_registry.{globalW, noteClosureMadeW, registerW}

-- A `$clos` struct whose capture set is EMPTY has fields that are ALL constant: the
-- code pointer is `ref.func $lam`, the arity is an `i32.const`, and the env is a
-- zero-length `array.new_fixed $argarr 0`.  Such a struct is identical at every entry
-- to the enclosing function, so it need not be rebuilt per entry: emit it ONCE as an
-- IMMUTABLE module global and read it with a single `global.get`.
--
-- This is NOT a port of the LLVM mechanism — that one hoists a flat `[2 x i64]`
-- `internal constant` cell and hands back a `ptrtoint` constant-expression (F8).  The
-- WasmGC representation is a GC struct, so the analogue is a global whose INITIALIZER
-- is a `struct.new`, which needs wasm-GC constant expressions.  Confirmed accepted by
-- this project's whole toolchain before the mechanism was written: `wasm-tools parse`,
-- `wasm-tools validate --features=all`, and the Node engine `test/wasm/run.js` uses
-- all accept `(global $g (ref $clos) (struct.new $clos (ref.func $l) (i32.const N)
-- (array.new_fixed $argarr 0)))` and read back field `$arity` correctly.  There is no
-- prior const-initialized global in this file (every other one is `mut` + a runtime
-- store), so that probe — not precedent — is what licenses this.
--
-- `ref.func` inside a global initializer self-declares the function reference (the
-- validator's `refs` set is collected from module fields OUTSIDE function bodies,
-- globals included), so no `(elem declare)` entry is required for validity — but the
-- call sites keep their existing `noteFuncRef` anyway, since the lifted code function
-- is also reachable through ordinary code paths.
--
-- SOUND because a `$clos` struct is never mutated after construction on any path: its
-- three fields are IMMUTABLE in the type (`$clos` declares no `mut` field).  Filling the
-- slots of a let-group's cycle writes an `$env` array, and only the array of a closure
-- built at that use site (`installLgCycle`): a hoisted one has an empty array.
--
-- Deduped by initializer TEXT: two references to the same capture-free closure share
-- one global.  That is observationally safe here for the same reason it is in LLVM —
-- a closure value has no identity in this language (no reference equality on
-- functions), and `$mdk_apply`/`$mdk_pap` only READ the struct, allocating any partial
-- application into a fresh cell.
export
wConstClos : Prog -> String -> Int -> List String
wConstClos prog lamName arity =
  let emit = progEmit prog
  noteClosureMadeW emit arity
  let origin = (progFnCtx prog).origin
  -- a global's initializer declares its own function reference, so only the
  -- function and the `$clos` type have to exist
  registerW emit (checkRef (WasmFunc (symNameW lamName)) origin)
  if emit.closureChecked then
    registerW emit (checkTypeUse "argarr" (symNameW lamName) origin)
  hoistConstW
    prog
    "$clos"
    "(struct.new $\{WC.closTypeName arity} (i32.const \{intToString arity}) (array.new_fixed $argarr 0) (ref.func \{lamName}))"

-- A dictionary whose every part is known at compile time is one immutable global,
-- built once at instantiation, instead of a table allocated at each use.  Its
-- initializer is a constant expression over `ref.func` of the slot functions and
-- the slot closures' globals, so it shares the closure globals' list and dedup.
export
wConstDict : Prog -> String -> List String
wConstDict prog initBody =
  let emit = progEmit prog
  if emit.closureChecked then
    registerW
      emit
      (checkTypeUse "dict" "constant dictionary" (progFnCtx prog).origin)
  hoistConstW prog "$dict" initBody

-- The global holding [initBody] of reference type [ty], hoisted on its first use
-- and shared by every later one: two equal initializers name one global.  An
-- initializer may read only globals hoisted before it, since the section keeps
-- hoisting order.
export
hoistConstW : Prog -> String -> String -> List String
hoistConstW prog ty initBody =
  let emit = progEmit prog
  match omLookup initBody !emit.constClosIdx
    Some g => [globalW prog "global.get" g]
    None =>
      let g = "$" ++ WN.wasmName (WN.WConstGlobal !emit.nextConstClosId)
      registerW
        emit
        (declareSymbol
          (WasmGlobal (symNameW g))
          GlobalDecl
          (progFnCtx prog).origin)
      emit.nextConstClosId := !emit.nextConstClosId + 1
      emit.constClosIdx := omInsert initBody g !emit.constClosIdx
      emit.constClosCells :=
        ConstCell { global = g, ty = ty, init = initBody }
          :: !emit.constClosCells
      [globalW prog "global.get" g]

-- the instructions of a constant expression as the text of a global's initializer
export
constantLinesW : List String -> String
constantLinesW ins = "\n    " ++ joinWith "\n    " ins ++ "\n  "

-- Whether [ins] is allowed in a global initializer: constants, `struct.new`,
-- `array.new_fixed`, and a read of an earlier hoisted (immutable) global.
export
staticOpOk : String -> Bool
staticOpOk ins =
  startsWith "i32.const " ins
    || startsWith "i64.const " ins
    || startsWith "f64.const " ins
    || ins == "ref.i31"
    || startsWith "struct.new " ins
    || startsWith "array.new_fixed " ins
    || startsWith ("global.get $" ++ WN.constGlobalPrefix) ins

-- the hoisted globals, in emission order.  Drained by emitRefProgram AFTER every body
-- has been emitted (the same after-body discipline the data segments and trap import use), so
-- this must be bound late even though the lines are placed with the other globals.
export
wConstClosGlobalLines : WasmEmit -> List String
wConstClosGlobalLines emit =
  map oneConstClosGlobal (reverseL !emit.constClosCells)

oneConstClosGlobal : ConstCell -> String
oneConstClosGlobal cell =
  "  (global \{cell.global} (ref \{cell.ty}) \{cell.init})"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true) (mem "WasmSymbol" true) (mem "checkRef" false) (mem "checkTypeUse" false) (mem "declareSymbol" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "symNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "ConstCell" true) (mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false) (mem "noteClosureMadeW" false) (mem "registerW" false))))
(DTypeSig true "wConstClos" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wConstClos" ((PVar "prog") (PVar "lamName") (PVar "arity")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "noteClosureMadeW") (EVar "emit")) (EVar "arity"))) (DoLet false false (PVar "origin") (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmFunc") (EApp (EVar "symNameW") (EVar "lamName")))) (EVar "origin")))) (DoExpr (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "checkTypeUse") (ELit (LString "argarr"))) (EApp (EVar "symNameW") (EVar "lamName"))) (EVar "origin"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hoistConstW") (EVar "prog")) (ELit (LString "$clos"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(struct.new $")) (EApp (EVar "$core.display") (EApp (EVar "WC.closTypeName") (EVar "arity")))) (ELit (LString " (i32.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ") (array.new_fixed $argarr 0) (ref.func "))) (EApp (EVar "$core.display") (EVar "lamName"))) (ELit (LString "))")))))))
(DTypeSig true "wConstDict" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wConstDict" ((PVar "prog") (PVar "initBody")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "checkTypeUse") (ELit (LString "dict"))) (ELit (LString "constant dictionary"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hoistConstW") (EVar "prog")) (ELit (LString "$dict"))) (EVar "initBody")))))
(DTypeSig true "hoistConstW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "hoistConstW" ((PVar "prog") (PVar "ty") (PVar "initBody")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "initBody")) (EUnOp "!" (EFieldAccess (EVar "emit") "constClosIdx"))) (arm (PCon "Some" (PVar "g")) () (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EVar "g")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "g") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WConstGlobal") (EUnOp "!" (EFieldAccess (EVar "emit") "nextConstClosId")))))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmGlobal") (EApp (EVar "symNameW") (EVar "g")))) (EVar "GlobalDecl")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "nextConstClosId")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "emit") "nextConstClosId")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "constClosIdx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "initBody")) (EVar "g")) (EUnOp "!" (EFieldAccess (EVar "emit") "constClosIdx"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "constClosCells")) (EBinOp "::" (ERecordCreate "ConstCell" ((fa "global" (EVar "g")) (fa "ty" (EVar "ty")) (fa "init" (EVar "initBody")))) (EUnOp "!" (EFieldAccess (EVar "emit") "constClosCells"))))) (DoExpr (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EVar "g"))))))))))
(DTypeSig true "constantLinesW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "constantLinesW" ((PVar "ins")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n    ")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n    "))) (EVar "ins"))) (ELit (LString "\n  "))))
(DTypeSig true "staticOpOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "staticOpOk" ((PVar "ins")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "i32.const "))) (EVar "ins")) (EApp (EApp (EVar "startsWith") (ELit (LString "i64.const "))) (EVar "ins"))) (EApp (EApp (EVar "startsWith") (ELit (LString "f64.const "))) (EVar "ins"))) (EBinOp "==" (EVar "ins") (ELit (LString "ref.i31")))) (EApp (EApp (EVar "startsWith") (ELit (LString "struct.new "))) (EVar "ins"))) (EApp (EApp (EVar "startsWith") (ELit (LString "array.new_fixed "))) (EVar "ins"))) (EApp (EApp (EVar "startsWith") (EBinOp "++" (ELit (LString "global.get $")) (EVar "WN.constGlobalPrefix"))) (EVar "ins"))))
(DTypeSig true "wConstClosGlobalLines" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wConstClosGlobalLines" ((PVar "emit")) (EApp (EApp (EVar "map") (EVar "oneConstClosGlobal")) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "constClosCells")))))
(DTypeSig false "oneConstClosGlobal" (TyFun (TyCon "ConstCell") (TyCon "String")))
(DFunDef false "oneConstClosGlobal" ((PVar "cell")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (global ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "cell") "global"))) (ELit (LString " (ref "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "cell") "ty"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "cell") "init"))) (ELit (LString ")"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true) (mem "WasmSymbol" true) (mem "checkRef" false) (mem "checkTypeUse" false) (mem "declareSymbol" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "symNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "ConstCell" true) (mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "progEmit" false) (mem "progFnCtx" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false) (mem "noteClosureMadeW" false) (mem "registerW" false))))
(DTypeSig true "wConstClos" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wConstClos" ((PVar "prog") (PVar "lamName") (PVar "arity")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "noteClosureMadeW") (EVar "emit")) (EVar "arity"))) (DoLet false false (PVar "origin") (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EVar "checkRef") (EApp (EVar "WasmFunc") (EApp (EVar "symNameW") (EVar "lamName")))) (EVar "origin")))) (DoExpr (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "checkTypeUse") (ELit (LString "argarr"))) (EApp (EVar "symNameW") (EVar "lamName"))) (EVar "origin"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hoistConstW") (EVar "prog")) (ELit (LString "$clos"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(struct.new $")) (EApp (EVar "$core.display") (EApp (EVar "WC.closTypeName") (EVar "arity")))) (ELit (LString " (i32.const "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ") (array.new_fixed $argarr 0) (ref.func "))) (EApp (EVar "$core.display") (EVar "lamName"))) (ELit (LString "))")))))))
(DTypeSig true "wConstDict" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wConstDict" ((PVar "prog") (PVar "initBody")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EIf (EFieldAccess (EVar "emit") "closureChecked") (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "checkTypeUse") (ELit (LString "dict"))) (ELit (LString "constant dictionary"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hoistConstW") (EVar "prog")) (ELit (LString "$dict"))) (EVar "initBody")))))
(DTypeSig true "hoistConstW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "hoistConstW" ((PVar "prog") (PVar "ty") (PVar "initBody")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "initBody")) (EUnOp "!" (EFieldAccess (EVar "emit") "constClosIdx"))) (arm (PCon "Some" (PVar "g")) () (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EVar "g")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "g") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WConstGlobal") (EUnOp "!" (EFieldAccess (EVar "emit") "nextConstClosId")))))) (DoExpr (EApp (EApp (EVar "registerW") (EVar "emit")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "WasmGlobal") (EApp (EVar "symNameW") (EVar "g")))) (EVar "GlobalDecl")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "nextConstClosId")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "emit") "nextConstClosId")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "constClosIdx")) (EApp (EApp (EApp (EVar "omInsert") (EVar "initBody")) (EVar "g")) (EUnOp "!" (EFieldAccess (EVar "emit") "constClosIdx"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "constClosCells")) (EBinOp "::" (ERecordCreate "ConstCell" ((fa "global" (EVar "g")) (fa "ty" (EVar "ty")) (fa "init" (EVar "initBody")))) (EUnOp "!" (EFieldAccess (EVar "emit") "constClosCells"))))) (DoExpr (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EVar "g"))))))))))
(DTypeSig true "constantLinesW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "constantLinesW" ((PVar "ins")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n    ")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n    "))) (EVar "ins"))) (ELit (LString "\n  "))))
(DTypeSig true "staticOpOk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "staticOpOk" ((PVar "ins")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "i32.const "))) (EVar "ins")) (EApp (EApp (EVar "startsWith") (ELit (LString "i64.const "))) (EVar "ins"))) (EApp (EApp (EVar "startsWith") (ELit (LString "f64.const "))) (EVar "ins"))) (EBinOp "==" (EVar "ins") (ELit (LString "ref.i31")))) (EApp (EApp (EVar "startsWith") (ELit (LString "struct.new "))) (EVar "ins"))) (EApp (EApp (EVar "startsWith") (ELit (LString "array.new_fixed "))) (EVar "ins"))) (EApp (EApp (EVar "startsWith") (EBinOp "++" (ELit (LString "global.get $")) (EVar "WN.constGlobalPrefix"))) (EVar "ins"))))
(DTypeSig true "wConstClosGlobalLines" (TyFun (TyCon "WasmEmit") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wConstClosGlobalLines" ((PVar "emit")) (EApp (EApp (EMethodRef "map") (EVar "oneConstClosGlobal")) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "constClosCells")))))
(DTypeSig false "oneConstClosGlobal" (TyFun (TyCon "ConstCell") (TyCon "String")))
(DFunDef false "oneConstClosGlobal" ((PVar "cell")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (global ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "cell") "global"))) (ELit (LString " (ref "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "cell") "ty"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "cell") "init"))) (ELit (LString ")"))))
