# META
source_lines=98
stages=DESUGAR,MARK
# SOURCE
-- What an evaluated expression is (`Value`), the environment a closure carries
-- (`EvalEnv`) and its frames.  The three are one type: a closure holds an
-- environment and a frame holds cells of values.

import frontend.ast.{Loc, Pat, Expr}
import hash_map as HM
import types.program_facts.{ProgramFacts}

-- [e] is the row the arrows inside a value may perform: a program evaluated with
-- `ioExternBindings` has values at `IO`, and an oracle's have no host effect.
--
-- `EvalEnv` takes the type of a value, not the row: the kind of a parameter used only
-- as another type's row argument is inferred as a type's, so a type that holds values
-- takes `Value e` whole.
public export data Value (e : Effect) =
  | VInt Int
  | VFloat Float
  | VString String
  | VChar String
  | VBool Bool
  | VUnit
  | VTuple (List (Value e))
  | VList (List (Value e))
  | VArray (Array (Value e))
  -- the `ByteBlock` builtin: a mutable buffer of bytes, each element held in
  -- 0..255.  The native cell is packed one byte per byte; here the backing is
  -- an `Array Int` and the packing is unobservable, so what the two engines
  -- have to agree on is the 0..255 domain -- every write masks, exactly as the
  -- native store truncates.
  | VByteBlock (Array Int)
  -- a `U64` as its high and low 32-bit halves, each `0 .. 2^32 - 1`: this program
  -- is compiled with a 63-bit `Int`, so it cannot hold the value in one word
  -- (INTEGER-TYPES-DESIGN §6.2).  Its arithmetic is `eval/u64_halves.mdk`'s.
  | VU64 Int Int
  -- an `I64`, as the halves of its two's complement pattern: `VU64`'s carrier
  -- with its own constructor, so an untyped path can never read one as the other.
  | VI64 Int Int
  | VCon String (List (Value e))
  | VRecord String (List (String, Value e))
  | VRef (Ref (Value e))
  -- env params body site.  The site is the first clause of the function the
  -- closure belongs to, where a call whose clauses all fall through is
  -- reported; `noTrapLoc` for a lambda or an impl method.
  | VClosure (EvalEnv (Value e)) (List Pat) Expr Loc
  -- A closure whose body is a host function of the environment its parameters extend.
  -- The Core IR evaluator (ir/core_ir_eval.mdk) builds these, and applies them with the
  -- functions that apply a `VClosure`.
  | VClosureF (EvalEnv (Value e)) (List Pat) (EvalEnv (Value e) -> <e> Value e)
  | VPrim (Value e -> <e> Value e)
  | VMulti (List (Value e))
  -- a deferred expression, run each time it is forced and never memoised: a
  -- module's `main` (never initialised, I4) and a nullary impl method, which is
  -- evaluated at every occurrence as a function of its dictionary
  | VThunk (Unit -> <e> Value e)
  -- the content of a top-level value's cell between installation and its
  -- initialiser; a read of it is an internal error naming the value
  | VUninit
  -- What the fall-through call (`fallthroughName`) answers: a guard chain fell through,
  -- so the clause did not match and dispatch tries the next one.
  | VFallthrough
  -- an impl method tagged for typeclass dispatch: head type, impl key, the arg
  -- positions that discriminate, args applied so far, and the underlying value
  | VTypedImpl String String (List Int) Int (Value e)
  -- A runtime dictionary: the instance word it selects by, the dictionaries the impl's
  -- `requires` names, and those of the interface's direct superinterfaces, in
  -- declaration order.  `EDictAt` passes one as a leading argument, and a method site in
  -- the callee narrows by it.  A nested instance (`List (List Int)`) reads its element's
  -- from the `requires` ones.  A projection (`RProj`) indexes the supers, then the
  -- `requires`, as one sequence.
  | VDict String (List (Value e)) (List (Value e))

-- An environment is a stack of frames, each from names to mutable cells, so a
-- recursive closure's own cell can be filled after the closure is built.
public export data EvalEnv v = EvalEnv ProgramFacts (List (EnvFrame v))

-- A call frame is a short list, scanned by name.  A module-level frame (a
-- module's own top-level names, its imports, the shared global and runtime
-- frames) holds hundreds of names and nearly every non-local reference misses
-- its way through all of them, so it also carries a name index.  The
-- index is built from the frame's own list, first entry winning, so a lookup
-- answers exactly what the scan would; cells are shared, so a later
-- back-patch or thunk force is seen through either.
public export data EnvFrame v =
  | ScanFrame (List (String, Ref v))
  | IndexedFrame (List (String, Ref v)) (HM.HashMap String (Ref v))

export
force : Value e -> <e> Value e
force (VThunk f) = f ()
force v = v

export
u64Value : (Int, Int) -> Value e
u64Value (hi, lo) = VU64 hi lo

export
i64Value : (Int, Int) -> Value e
i64Value (hi, lo) = VI64 hi lo
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "Pat" false) (mem "Expr" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DData Public "Value" ("e") ((variant "VInt" (ConPos (TyCon "Int"))) (variant "VFloat" (ConPos (TyCon "Float"))) (variant "VString" (ConPos (TyCon "String"))) (variant "VChar" (ConPos (TyCon "String"))) (variant "VBool" (ConPos (TyCon "Bool"))) (variant "VUnit" (ConPos)) (variant "VTuple" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VList" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VArray" (ConPos (TyApp (TyCon "Array") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VByteBlock" (ConPos (TyApp (TyCon "Array") (TyCon "Int")))) (variant "VU64" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "VI64" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "VCon" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VRecord" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))) (variant "VRef" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VClosure" (ConPos (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))) (variant "VClosureF" (ConPos (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (variant "VPrim" (ConPos (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (variant "VMulti" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VThunk" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (variant "VUninit" (ConPos)) (variant "VFallthrough" (ConPos)) (variant "VTypedImpl" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (variant "VDict" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))) ())
(DData Public "EvalEnv" ("v") ((variant "EvalEnv" (ConPos (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyVar "v")))))) ())
(DData Public "EnvFrame" ("v") ((variant "ScanFrame" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))))) (variant "IndexedFrame" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyVar "v")))))) ())
(DTypeSig true "force" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "force" ((PCon "VThunk" (PVar "f"))) (EApp (EVar "f") (ELit LUnit)))
(DFunDef false "force" ((PVar "v")) (EVar "v"))
(DTypeSig true "u64Value" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "u64Value" ((PTuple (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DTypeSig true "i64Value" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "i64Value" ((PTuple (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VI64") (EVar "hi")) (EVar "lo")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "Pat" false) (mem "Expr" false))))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DData Public "Value" ("e") ((variant "VInt" (ConPos (TyCon "Int"))) (variant "VFloat" (ConPos (TyCon "Float"))) (variant "VString" (ConPos (TyCon "String"))) (variant "VChar" (ConPos (TyCon "String"))) (variant "VBool" (ConPos (TyCon "Bool"))) (variant "VUnit" (ConPos)) (variant "VTuple" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VList" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VArray" (ConPos (TyApp (TyCon "Array") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VByteBlock" (ConPos (TyApp (TyCon "Array") (TyCon "Int")))) (variant "VU64" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "VI64" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "VCon" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VRecord" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))) (variant "VRef" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VClosure" (ConPos (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc"))) (variant "VClosureF" (ConPos (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (variant "VPrim" (ConPos (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (variant "VMulti" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))) (variant "VThunk" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (variant "VUninit" (ConPos)) (variant "VFallthrough" (ConPos)) (variant "VTypedImpl" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (variant "VDict" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))) ())
(DData Public "EvalEnv" ("v") ((variant "EvalEnv" (ConPos (TyCon "ProgramFacts") (TyApp (TyCon "List") (TyApp (TyCon "EnvFrame") (TyVar "v")))))) ())
(DData Public "EnvFrame" ("v") ((variant "ScanFrame" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))))) (variant "IndexedFrame" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyVar "v")))) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyApp (TyCon "Ref") (TyVar "v")))))) ())
(DTypeSig true "force" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "force" ((PCon "VThunk" (PVar "f"))) (EApp (EVar "f") (ELit LUnit)))
(DFunDef false "force" ((PVar "v")) (EVar "v"))
(DTypeSig true "u64Value" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "u64Value" ((PTuple (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DTypeSig true "i64Value" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "i64Value" ((PTuple (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VI64") (EVar "hi")) (EVar "lo")))
