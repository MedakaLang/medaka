# META
source_lines=73
stages=DESUGAR,MARK
# SOURCE
-- The operator tables: which operators are arithmetic, equality or comparison, and
-- the LLVM mnemonic of each on integers and on doubles.

-- The arithmetic operators with an int and a float instruction.  `::` and
-- `++` survive lowering as CBinPrim but are NOT arithmetic — they fall to the gap.
export
isArithOp : String -> Bool
isArithOp op = op == "+" || op == "-" || op == "*" || op == "/" || op == "%"

export
isEqOp : String -> Bool
isEqOp op = op == "==" || op == "/="

export
intOp : String -> String
intOp "+" = "add"
intOp "-" = "sub"
intOp "*" = "mul"
intOp "/" = "sdiv"  -- OCaml `/` truncates toward zero; sdiv matches
intOp "%" = "srem"  -- OCaml `mod` sign-of-dividend; srem matches
intOp op = panic ("llvm: unsupported int operator " ++ op)

export
floatOp : String -> String
floatOp "+" = "fadd"
floatOp "-" = "fsub"
floatOp "*" = "fmul"
floatOp "/" = "fdiv"
floatOp "%" = "frem"  -- OCaml Float.rem == C fmod == LLVM frem
floatOp op = panic ("llvm: unsupported float operator " ++ op)

-- G3: the runtime tag-dispatched numeric helper for a POLYMORPHIC Num operand
-- (mdk_num_* branch on the low bit: Int → int op, boxed Float → float op).
export
numOp : String -> String
numOp "+" = "mdk_num_add"
numOp "-" = "mdk_num_sub"
numOp "*" = "mdk_num_mul"
numOp "/" = "mdk_num_div"
numOp "%" = "mdk_num_mod"
numOp op = panic ("llvm: unsupported num operator " ++ op)

export
intPred : String -> String
intPred "==" = "eq"
intPred "/=" = "ne"
intPred "<" = "slt"
intPred ">" = "sgt"
intPred "<=" = "sle"
intPred ">=" = "sge"
intPred op = panic ("llvm: unsupported comparison " ++ op)

-- IEEE-754 comparison predicates (issue #285).  `==`/`<`/`>`/`<=`/`>=` are all
-- ORDERED (`o*`): every relational comparison against NaN is false, which is
-- correct IEEE semantics.  `/=` is the LONE exception — `a /= b` must be TRUE
-- when either operand is NaN — so it needs the UNORDERED-or-not-equal predicate
-- `une`, not the ordered `one` (which is false for NaN and would break both IEEE
-- and the identity `(a /= b) == not (a == b)`).  Matches eval and the wasm backend's
-- `f64.ne` (also une-equivalent).
export
floatPred : String -> String
floatPred "==" = "oeq"
floatPred "/=" = "une"
floatPred "<" = "olt"
floatPred ">" = "ogt"
floatPred "<=" = "ole"
floatPred ">=" = "oge"
floatPred op = panic ("llvm: unsupported comparison " ++ op)

export
isCmpOp : String -> Bool
isCmpOp op =
  op == "==" || op == "/=" || op == "<" || op == ">" || op == "<=" || op == ">="
# DESUGAR
(DTypeSig true "isArithOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isArithOp" ((PVar "op")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EBinOp "==" (EVar "op") (ELit (LString "-")))) (EBinOp "==" (EVar "op") (ELit (LString "*")))) (EBinOp "==" (EVar "op") (ELit (LString "/")))) (EBinOp "==" (EVar "op") (ELit (LString "%")))))
(DTypeSig true "isEqOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isEqOp" ((PVar "op")) (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))))
(DTypeSig true "intOp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intOp" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "intOp" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "intOp" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "intOp" ((PLit (LString "/"))) (ELit (LString "sdiv")))
(DFunDef false "intOp" ((PLit (LString "%"))) (ELit (LString "srem")))
(DFunDef false "intOp" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported int operator ")) (EVar "op"))))
(DTypeSig true "floatOp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "floatOp" ((PLit (LString "+"))) (ELit (LString "fadd")))
(DFunDef false "floatOp" ((PLit (LString "-"))) (ELit (LString "fsub")))
(DFunDef false "floatOp" ((PLit (LString "*"))) (ELit (LString "fmul")))
(DFunDef false "floatOp" ((PLit (LString "/"))) (ELit (LString "fdiv")))
(DFunDef false "floatOp" ((PLit (LString "%"))) (ELit (LString "frem")))
(DFunDef false "floatOp" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported float operator ")) (EVar "op"))))
(DTypeSig true "numOp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "numOp" ((PLit (LString "+"))) (ELit (LString "mdk_num_add")))
(DFunDef false "numOp" ((PLit (LString "-"))) (ELit (LString "mdk_num_sub")))
(DFunDef false "numOp" ((PLit (LString "*"))) (ELit (LString "mdk_num_mul")))
(DFunDef false "numOp" ((PLit (LString "/"))) (ELit (LString "mdk_num_div")))
(DFunDef false "numOp" ((PLit (LString "%"))) (ELit (LString "mdk_num_mod")))
(DFunDef false "numOp" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported num operator ")) (EVar "op"))))
(DTypeSig true "intPred" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intPred" ((PLit (LString "=="))) (ELit (LString "eq")))
(DFunDef false "intPred" ((PLit (LString "/="))) (ELit (LString "ne")))
(DFunDef false "intPred" ((PLit (LString "<"))) (ELit (LString "slt")))
(DFunDef false "intPred" ((PLit (LString ">"))) (ELit (LString "sgt")))
(DFunDef false "intPred" ((PLit (LString "<="))) (ELit (LString "sle")))
(DFunDef false "intPred" ((PLit (LString ">="))) (ELit (LString "sge")))
(DFunDef false "intPred" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported comparison ")) (EVar "op"))))
(DTypeSig true "floatPred" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "floatPred" ((PLit (LString "=="))) (ELit (LString "oeq")))
(DFunDef false "floatPred" ((PLit (LString "/="))) (ELit (LString "une")))
(DFunDef false "floatPred" ((PLit (LString "<"))) (ELit (LString "olt")))
(DFunDef false "floatPred" ((PLit (LString ">"))) (ELit (LString "ogt")))
(DFunDef false "floatPred" ((PLit (LString "<="))) (ELit (LString "ole")))
(DFunDef false "floatPred" ((PLit (LString ">="))) (ELit (LString "oge")))
(DFunDef false "floatPred" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported comparison ")) (EVar "op"))))
(DTypeSig true "isCmpOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCmpOp" ((PVar "op")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))) (EBinOp "==" (EVar "op") (ELit (LString "<")))) (EBinOp "==" (EVar "op") (ELit (LString ">")))) (EBinOp "==" (EVar "op") (ELit (LString "<=")))) (EBinOp "==" (EVar "op") (ELit (LString ">=")))))
# MARK
(DTypeSig true "isArithOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isArithOp" ((PVar "op")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "+"))) (EBinOp "==" (EVar "op") (ELit (LString "-")))) (EBinOp "==" (EVar "op") (ELit (LString "*")))) (EBinOp "==" (EVar "op") (ELit (LString "/")))) (EBinOp "==" (EVar "op") (ELit (LString "%")))))
(DTypeSig true "isEqOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isEqOp" ((PVar "op")) (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))))
(DTypeSig true "intOp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intOp" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "intOp" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "intOp" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "intOp" ((PLit (LString "/"))) (ELit (LString "sdiv")))
(DFunDef false "intOp" ((PLit (LString "%"))) (ELit (LString "srem")))
(DFunDef false "intOp" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported int operator ")) (EVar "op"))))
(DTypeSig true "floatOp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "floatOp" ((PLit (LString "+"))) (ELit (LString "fadd")))
(DFunDef false "floatOp" ((PLit (LString "-"))) (ELit (LString "fsub")))
(DFunDef false "floatOp" ((PLit (LString "*"))) (ELit (LString "fmul")))
(DFunDef false "floatOp" ((PLit (LString "/"))) (ELit (LString "fdiv")))
(DFunDef false "floatOp" ((PLit (LString "%"))) (ELit (LString "frem")))
(DFunDef false "floatOp" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported float operator ")) (EVar "op"))))
(DTypeSig true "numOp" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "numOp" ((PLit (LString "+"))) (ELit (LString "mdk_num_add")))
(DFunDef false "numOp" ((PLit (LString "-"))) (ELit (LString "mdk_num_sub")))
(DFunDef false "numOp" ((PLit (LString "*"))) (ELit (LString "mdk_num_mul")))
(DFunDef false "numOp" ((PLit (LString "/"))) (ELit (LString "mdk_num_div")))
(DFunDef false "numOp" ((PLit (LString "%"))) (ELit (LString "mdk_num_mod")))
(DFunDef false "numOp" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported num operator ")) (EVar "op"))))
(DTypeSig true "intPred" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intPred" ((PLit (LString "=="))) (ELit (LString "eq")))
(DFunDef false "intPred" ((PLit (LString "/="))) (ELit (LString "ne")))
(DFunDef false "intPred" ((PLit (LString "<"))) (ELit (LString "slt")))
(DFunDef false "intPred" ((PLit (LString ">"))) (ELit (LString "sgt")))
(DFunDef false "intPred" ((PLit (LString "<="))) (ELit (LString "sle")))
(DFunDef false "intPred" ((PLit (LString ">="))) (ELit (LString "sge")))
(DFunDef false "intPred" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported comparison ")) (EVar "op"))))
(DTypeSig true "floatPred" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "floatPred" ((PLit (LString "=="))) (ELit (LString "oeq")))
(DFunDef false "floatPred" ((PLit (LString "/="))) (ELit (LString "une")))
(DFunDef false "floatPred" ((PLit (LString "<"))) (ELit (LString "olt")))
(DFunDef false "floatPred" ((PLit (LString ">"))) (ELit (LString "ogt")))
(DFunDef false "floatPred" ((PLit (LString "<="))) (ELit (LString "ole")))
(DFunDef false "floatPred" ((PLit (LString ">="))) (ELit (LString "oge")))
(DFunDef false "floatPred" ((PVar "op")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: unsupported comparison ")) (EVar "op"))))
(DTypeSig true "isCmpOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCmpOp" ((PVar "op")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))) (EBinOp "==" (EVar "op") (ELit (LString "<")))) (EBinOp "==" (EVar "op") (ELit (LString ">")))) (EBinOp "==" (EVar "op") (ELit (LString "<=")))) (EBinOp "==" (EVar "op") (ELit (LString ">=")))))
