# META
source_lines=89
stages=DESUGAR,MARK
# SOURCE
-- An extern lowered in line: what each operand is on the stack as, and the
-- instructions after them all.

import support.util.{filterList, listLen}
import backend.wasm_emit_prim.{unboxI64W, unboxU64W}
import backend.wasm_emit_prog.{Prog(..)}
import backend.wasm_emit_calls.{boxIntW, rtCallW}

-- An operand is emitted as a `(ref eq)` and converted before the next one.  The forms
-- other than `Converted` also leave out the boxing of an operand that was just boxed.
public export data OperandW =
  | Converted (List String)  -- by these instructions
  | AsInt  -- an Int as an i64
  -- an Int as an i32: one past either end of i32 is that end, so an index, a bound or
  -- a count that was out of range stays so
  | AsI32
  | AsLowI32  -- the low 32 bits of an Int
  | AsIndex  -- an index already held to its container's bounds, as an i32
  | AsFloat  -- a Float as an f64
  | Discarded  -- evaluated for its effects only
  | Constant (List String)  -- no operand: instructions the next one is pushed over

-- The rest is suspended because writing it interns what it names, and the operands,
-- which are written first, intern theirs before it.
public export data ExternCallW =
  ExternCallW (List OperandW) (Unit -> List String)

export
asRef : OperandW
asRef = Converted []

export
asStr : OperandW
asStr = Converted ["ref.cast (ref $str)"]

export
asArray : OperandW
asArray = Converted ["ref.cast (ref $arr)"]

export
asBlock : OperandW
asBlock = Converted ["ref.cast (ref $u8arr)"]

-- a Char's codepoint, or a Bool's 0 or 1
export
asChar : OperandW
asChar = Converted ["ref.cast (ref i31)", "i31.get_u"]

export
asFloatCell : OperandW
asFloatCell = Converted ["ref.cast (ref $float)"]

-- a Float as an f64, read back out of a box even when it was just boxed
export
asStoredFloat : OperandW
asStoredFloat = Converted ["ref.cast (ref $float)", "struct.get $float 0"]

export
asU64 : OperandW
asU64 = Converted unboxU64W

export
asI64 : OperandW
asI64 = Converted unboxI64W

-- the `Unit` value
export
unitW : List String
unitW = ["i32.const 0", "ref.i31"]

export
inlineW : List OperandW -> (Unit -> List String) -> Option ExternCallW
inlineW operands rest = Some (ExternCallW operands rest)

-- a call of the runtime function [fn], then [after]
export
runtimeW : Prog -> List OperandW -> String -> List String -> Option ExternCallW
runtimeW prog operands fn after = inlineW operands (_ =>
  rtCallW prog fn (listLen (filterList isPassed operands)) :: after)

isPassed : OperandW -> Bool
isPassed Discarded = False
isPassed (Constant _) = False
isPassed _ = True

-- [instrs], which leave an i64 that is an Int's word
export
intW : Prog -> List OperandW -> (Unit -> List String) -> Option ExternCallW
intW prog operands instrs = inlineW operands (_ => instrs () ++ [boxIntW prog])
# DESUGAR
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prim") ((mem "unboxI64W" false) (mem "unboxU64W" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "boxIntW" false) (mem "rtCallW" false))))
(DData Public "OperandW" () ((variant "Converted" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "AsInt" (ConPos)) (variant "AsI32" (ConPos)) (variant "AsLowI32" (ConPos)) (variant "AsIndex" (ConPos)) (variant "AsFloat" (ConPos)) (variant "Discarded" (ConPos)) (variant "Constant" (ConPos (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Public "ExternCallW" () ((variant "ExternCallW" (ConPos (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "asRef" (TyCon "OperandW"))
(DFunDef false "asRef" () (EApp (EVar "Converted") (EListLit)))
(DTypeSig true "asStr" (TyCon "OperandW"))
(DFunDef false "asStr" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $str)")))))
(DTypeSig true "asArray" (TyCon "OperandW"))
(DFunDef false "asArray" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $arr)")))))
(DTypeSig true "asBlock" (TyCon "OperandW"))
(DFunDef false "asBlock" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $u8arr)")))))
(DTypeSig true "asChar" (TyCon "OperandW"))
(DFunDef false "asChar" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")))))
(DTypeSig true "asFloatCell" (TyCon "OperandW"))
(DFunDef false "asFloatCell" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $float)")))))
(DTypeSig true "asStoredFloat" (TyCon "OperandW"))
(DFunDef false "asStoredFloat" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $float)")) (ELit (LString "struct.get $float 0")))))
(DTypeSig true "asU64" (TyCon "OperandW"))
(DFunDef false "asU64" () (EApp (EVar "Converted") (EVar "unboxU64W")))
(DTypeSig true "asI64" (TyCon "OperandW"))
(DFunDef false "asI64" () (EApp (EVar "Converted") (EVar "unboxI64W")))
(DTypeSig true "unitW" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "unitW" () (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))))
(DTypeSig true "inlineW" (TyFun (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "inlineW" ((PVar "operands") (PVar "rest")) (EApp (EVar "Some") (EApp (EApp (EVar "ExternCallW") (EVar "operands")) (EVar "rest"))))
(DTypeSig true "runtimeW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ExternCallW")))))))
(DFunDef false "runtimeW" ((PVar "prog") (PVar "operands") (PVar "fn") (PVar "after")) (EApp (EApp (EVar "inlineW") (EVar "operands")) (ELam (PWild) (EBinOp "::" (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EVar "fn")) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "isPassed")) (EVar "operands")))) (EVar "after")))))
(DTypeSig false "isPassed" (TyFun (TyCon "OperandW") (TyCon "Bool")))
(DFunDef false "isPassed" ((PCon "Discarded")) (EVar "False"))
(DFunDef false "isPassed" ((PCon "Constant" PWild)) (EVar "False"))
(DFunDef false "isPassed" (PWild) (EVar "True"))
(DTypeSig true "intW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))
(DFunDef false "intW" ((PVar "prog") (PVar "operands") (PVar "instrs")) (EApp (EApp (EVar "inlineW") (EVar "operands")) (ELam (PWild) (EBinOp "++" (EApp (EVar "instrs") (ELit LUnit)) (EListLit (EApp (EVar "boxIntW") (EVar "prog")))))))
# MARK
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prim") ((mem "unboxI64W" false) (mem "unboxU64W" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "boxIntW" false) (mem "rtCallW" false))))
(DData Public "OperandW" () ((variant "Converted" (ConPos (TyApp (TyCon "List") (TyCon "String")))) (variant "AsInt" (ConPos)) (variant "AsI32" (ConPos)) (variant "AsLowI32" (ConPos)) (variant "AsIndex" (ConPos)) (variant "AsFloat" (ConPos)) (variant "Discarded" (ConPos)) (variant "Constant" (ConPos (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Public "ExternCallW" () ((variant "ExternCallW" (ConPos (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "asRef" (TyCon "OperandW"))
(DFunDef false "asRef" () (EApp (EVar "Converted") (EListLit)))
(DTypeSig true "asStr" (TyCon "OperandW"))
(DFunDef false "asStr" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $str)")))))
(DTypeSig true "asArray" (TyCon "OperandW"))
(DFunDef false "asArray" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $arr)")))))
(DTypeSig true "asBlock" (TyCon "OperandW"))
(DFunDef false "asBlock" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $u8arr)")))))
(DTypeSig true "asChar" (TyCon "OperandW"))
(DFunDef false "asChar" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")))))
(DTypeSig true "asFloatCell" (TyCon "OperandW"))
(DFunDef false "asFloatCell" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $float)")))))
(DTypeSig true "asStoredFloat" (TyCon "OperandW"))
(DFunDef false "asStoredFloat" () (EApp (EVar "Converted") (EListLit (ELit (LString "ref.cast (ref $float)")) (ELit (LString "struct.get $float 0")))))
(DTypeSig true "asU64" (TyCon "OperandW"))
(DFunDef false "asU64" () (EApp (EVar "Converted") (EVar "unboxU64W")))
(DTypeSig true "asI64" (TyCon "OperandW"))
(DFunDef false "asI64" () (EApp (EVar "Converted") (EVar "unboxI64W")))
(DTypeSig true "unitW" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "unitW" () (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))))
(DTypeSig true "inlineW" (TyFun (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "ExternCallW")))))
(DFunDef false "inlineW" ((PVar "operands") (PVar "rest")) (EApp (EVar "Some") (EApp (EApp (EVar "ExternCallW") (EVar "operands")) (EVar "rest"))))
(DTypeSig true "runtimeW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ExternCallW")))))))
(DFunDef false "runtimeW" ((PVar "prog") (PVar "operands") (PVar "fn") (PVar "after")) (EApp (EApp (EVar "inlineW") (EVar "operands")) (ELam (PWild) (EBinOp "::" (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EVar "fn")) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "isPassed")) (EVar "operands")))) (EVar "after")))))
(DTypeSig false "isPassed" (TyFun (TyCon "OperandW") (TyCon "Bool")))
(DFunDef false "isPassed" ((PCon "Discarded")) (EVar "False"))
(DFunDef false "isPassed" ((PCon "Constant" PWild)) (EVar "False"))
(DFunDef false "isPassed" (PWild) (EVar "True"))
(DTypeSig true "intW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))
(DFunDef false "intW" ((PVar "prog") (PVar "operands") (PVar "instrs")) (EApp (EApp (EVar "inlineW") (EVar "operands")) (ELam (PWild) (EBinOp "++" (EApp (EVar "instrs") (ELit LUnit)) (EListLit (EApp (EVar "boxIntW") (EVar "prog")))))))
