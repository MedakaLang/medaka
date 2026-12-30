# META
source_lines=300
stages=DESUGAR,MARK
# SOURCE
-- What a register of the function being emitted can hold (`LTy`), the kinds a raw
-- worker passes and returns (`RawKind`, `RawWorker`), a function's signature, and
-- the local environment that maps a source name to its register.

import frontend.ast.{isTaggedFixedHead}
import support.ordmap.{OrdMap, omInsert, omLookup, omHasKey, omKeys}
import support.util.{reverseL, joinNl, dedup}
import types.runtime_types.{RuntimeType(..)}

-- map a scalar type-head NAME (a CBinPrim's stamped tag) to a definite scalar
-- LTy, or None when it is not a known scalar.
export
fieldNameToLTy : String -> Option LTy
fieldNameToLTy "Float" = Some LTFloat
fieldNameToLTy "Bool" = Some LTBool
fieldNameToLTy "Int" = Some LTInt
fieldNameToLTy "Char" = Some LTChar
fieldNameToLTy "String" = Some LTStr
fieldNameToLTy "U64" = Some LTU64
fieldNameToLTy "I64" = Some LTI64
fieldNameToLTy n = if isTaggedFixedHead n then Some LTInt else None

-- The static type of an emitted word, which picks the instruction and the print
-- routine.  A case that no arithmetic or print site reads carries no payload type.
--   LTCon      a constructor, record, tuple, list or array
--   LTUnit     the word is never read
--   LTUnknown  the result of a `++` whose operands' type is unknown.  Its value is
--              right (@mdk_append looks at the cell), but it may be a list, so a
--              further `++` must go through @mdk_append again, not the string append.
--              Print and equality treat it as a String.
--   LTNum      a word whose type the program does not state (`RTValue`), Int or Float
--              when the program runs: its arithmetic calls the runtime's @mdk_num_*.
public export data LTy =
  | LTInt
  | LTFloat
  | LTBool
  | LTCon
  | LTClosure
  | LTStr
  | LTUnit
  | LTChar
  | LTUnknown
  | LTNum
  -- LTFloatU: the register holds an unboxed `double`, not an i64 word: a `let`'s
  -- Float, or a parameter of a raw worker.  Every read through `lookupVarG` boxes
  -- it back to an i64 word (escape coercion); only `floatVarReg` gives it raw.
  | LTFloatU
  -- LTFloatS: LTFloatU whose box is kept: the slot `boxSlot` names after the
  -- register holds the box word, 0 until a read as a word makes the box.
  | LTFloatS
  -- LTU64: a boxed `U64` cell word (`boxU64`).  Its own constructor rather than
  -- `LTCon` or `LTInt`, so a path keyed on the operand type (the unstamped
  -- arithmetic and comparison fallbacks, unary minus, the auto-print) can take the
  -- unsigned payload instead of an Int untag or a Float unbox.
  | LTU64
  -- LTI64: a boxed `I64` cell word (`boxI64`): U64's payload read signed, under
  -- a header of its own, so the same LTy-keyed paths order, divide and print it
  -- signed.
  | LTI64
  -- LTU64U: the register holds a `U64`'s raw 64-bit payload, not a cell word:
  -- a `let` whose value is statically `U64`, or a `U64` parameter of a raw
  -- worker (`rawWorkerOf`).  `emitU64Raw` reads it as is; every other read
  -- goes through `lookupVarG`, which boxes it (escape coercion), as LTFloatU's do.
  | LTU64U
  -- LTU32U: the register is an `i32` holding a `U32`, not a tagged word: a `let`
  -- whose value is statically `U32`, or a `U32` parameter of a raw worker
  -- (`rawWorkerOf`).  `emitU32Raw` reads
  -- it as is; `lookupVarG` retags it.
  | LTU32U
  -- LTI32U: LTU32U's `i32` holding an `I32`.  The bits are read the same way;
  -- `lookupVarG` sign-extends where LTU32U zero-extends.
  | LTI32U

-- a function's signature: its parameter types (in order) and its return
-- type, from its stamps (`bindSig`).  At the LLVM ABI every value is a uniform
-- i64 word regardless (Int immediate, Bool immediate, Float
-- boxed-pointer-as-i64), so a signature changes no `define`/`call` LLVM type: it
-- only drives the static LTy bookkeeping that picks int-vs-float instructions in
-- the body and the print routine for a result.
public export data FnSig = FnSig (List LTy) LTy

-- is `x` a local (let/param) binding in the current emit env?  Used to let a local
-- shadow the prelude math/bound constants (pi/e/intMaxBound/…) above.
export
isLocal : OrdMap (String, LTy) -> String -> Bool
isLocal env x = isSome (omLookup x env)

-- An annotated single-clause function whose declared signature names `U64` or
-- `U32` in a parameter or the result gets a raw worker (`LRawWorker`): the same
-- body, with each such parameter held raw (a `U64` as its 64-bit payload,
-- LTU64U; a `U32` as an `i32`, LTU32U) and such a result returned raw.
-- The function's own symbol stays the uniform-ABI entry, a wrapper that unboxes or untags,
-- calls the worker, and boxes or retags.  A saturated direct call calls the
-- worker, so the value crosses the call with no cell and no tag, and a tail
-- self-call in the worker is a loop on raw registers.  The declared signature
-- is what typecheck checked, so a position is raw only where the program says
-- `U64` or `U32`.  An `I32` position is raw as a U32's is (RawI32, an `i32`),
-- and differs only where it is retagged: sign-extended, not zero-extended.
--
-- A function that computes with a `Float` it takes or returns has one too, with
-- or without a signature and whatever its clauses (`collectFloatWorkers`).  The
-- `Float` is raw as a `double` alone (RawF64), or as a `double` beside the word of
-- its box, 0 when it has none (RawF64B).
public export data RawKind =
  | RawWord
  | RawU64
  | RawU32
  | RawI32
  | RawF64
  | RawF64B

public export data RawWorker = RawWorker Int (List RawKind) RawKind

export
rawKindOfHead : String -> RawKind
rawKindOfHead "U64" = RawU64
rawKindOfHead "U32" = RawU32
rawKindOfHead "I32" = RawI32
rawKindOfHead _ = RawWord

-- the raw kind a value of runtime type [t] travels as in a raw worker
export
rawKindOfStamp : RuntimeType -> RawKind
rawKindOfStamp RTU64 = RawU64
rawKindOfStamp RTU32 = RawU32
rawKindOfStamp RTI32 = RawI32
rawKindOfStamp _ = RawWord

-- the LLVM type a value of this kind travels as.
export
rawKindTy : RawKind -> String
rawKindTy RawU32 = "i32"
rawKindTy RawI32 = "i32"
rawKindTy RawF64 = "double"
rawKindTy RawF64B = "{ double, i64 }"
rawKindTy _ = "i64"

export
isRawWord : RawKind -> Bool
isRawWord RawWord = True
isRawWord _ = False

-- a kind that holds a Float's `double`.
export
isRawF64 : RawKind -> Bool
isRawF64 RawF64 = True
isRawF64 RawF64B = True
isRawF64 _ = False

-- a kind held as an `i32` (a U32 or an I32).
export
isRaw32 : RawKind -> Bool
isRaw32 RawU32 = True
isRaw32 RawI32 = True
isRaw32 _ = False

export
sameRawKind : RawKind -> RawKind -> Bool
sameRawKind RawWord RawWord = True
sameRawKind RawU64 RawU64 = True
sameRawKind RawU32 RawU32 = True
sameRawKind RawI32 RawI32 = True
sameRawKind RawF64 RawF64 = True
sameRawKind RawF64B RawF64B = True
sameRawKind _ _ = False

-- the LTy of a local holding an `i32` of kind `k`.
export
w32LocalLTy : RawKind -> LTy
w32LocalLTy RawI32 = LTI32U
w32LocalLTy _ = LTU32U

export
isStrLTy : LTy -> Bool
isStrLTy LTStr = True
-- LTUnknown (chained-`++` result) follows LTStr for `==`/`/=`: route through the
-- runtime string/value discriminator rather than a pointer-identity icmp.
isStrLTy LTUnknown = True
isStrLTy _ = False

export
isU64LTy : LTy -> Bool
isU64LTy LTU64 = True
isU64LTy _ = False

export
isI64LTy : LTy -> Bool
isI64LTy LTI64 = True
isI64LTy _ = False

export
isLTUnknown : LTy -> Bool
isLTUnknown LTUnknown = True
isLTUnknown _ = False

-- keep only the names present as keys in the emit env (the capturable locals);
-- drop free names that resolve to top-level globals (known fns / ctors).
export
keepInEnv : OrdMap (String, LTy) -> List String -> List String
keepInEnv _ [] = []
keepInEnv env (k :: rest) =
  if envHasKey env k then k :: keepInEnv env rest else keepInEnv env rest

envHasKey : OrdMap (String, LTy) -> String -> Bool
envHasKey env k = omHasKey k env

-- left-biased env union — `left`'s bindings win a same-name collision.  Mirrors
-- a `left ++ right` first-match-wins list concat (which composes a
-- closure's captures/self-ref/params into one starting env), but O(|left| log n)
-- instead of a linear scan per later lookup.
export
envMergeL : OrdMap (String, LTy) -> OrdMap (String, LTy) -> OrdMap (String, LTy)
envMergeL left right = envMergeLKeys (omKeys left) left right

envMergeLKeys : List String ->
  OrdMap (String, LTy) ->
  OrdMap (String, LTy) ->
  OrdMap (String, LTy)
envMergeLKeys xs0 left right = go xs0
  where
    go [] = right
    go (k :: rest) = match omLookup k left
      Some v => omInsert k v (go rest)
      None => go rest

-- The names in order, each at its last occurrence.  `support.util.dedup` keeps the
-- first, and the order here is the order of a closure's captures.
export
dedupS : List String -> List String
dedupS xs = reverseL (dedup (reverseL xs))

-- What a type's constructors let a test of its discriminant assume, in place of the
-- general `loadDiscriminant`.
--   RepAllImm     every ctor of the type is nullary ⇒ every value is ONE immediate
--                 word ⇒ the scrutinee word IS the discriminant, compared against
--                 the ctor's whole immediate encoding.  No instruction at all.
--   RepAllBox     every ctor takes fields ⇒ every value is a boxed cell ⇒ the
--                 header load is the tag (pointer-guarded: `loadTagGuarded`).
--   RepTwoSplit c exactly two ctors, `c` nullary and the other boxed ⇒ one compare
--                 against `c`'s immediate word decides `c`, and the guarded header
--                 load answers the other — branchless, no blocks, no phi.
--   RepMixed      unproven (≥3 ctors of both shapes, or a roster that cannot be
--                 determined) ⇒ the generic `loadDiscriminant`, unchanged.
--   RepOption     `Some`/`None`, which have no cell (see `noneWord`) ⇒ the
--                 register is 1 for the `None` word and 0 for any other.  It
--                 loads nothing, and unlike the cases above it is a premise: on
--                 a word that is no `Option` it answers `Some`.
-- Every case is derived POSITIVELY from the constructor table; anything not proved
-- lands in RepMixed.  Each case is also TOTAL on an arbitrary word, which is what
-- bounds the cost of getting one wrong: a rep that does not describe the actual
-- scrutinee yields a discriminant matching no constructor of the claimed type, so
-- the switch takes its default (the next clause, or the
-- `@mdk_nonexhaustive_match` abort) instead of a wrong arm or a wild load.  The
-- fast paths are therefore an optimisation only — never a soundness premise.
public export data DiscRep =
  | RepAllImm
  | RepAllBox
  | RepTwoSplit String
  | RepMixed
  | RepOption

-- a textual key of a worker map, to see a pass change nothing.
export
rawWorkerKey : OrdMap RawWorker -> String
rawWorkerKey m =
  joinNl (map (k => rawWorkerEntryKey k (omLookup k m)) (omKeys m))

rawWorkerEntryKey : String -> Option RawWorker -> String
rawWorkerEntryKey k (Some (RawWorker _ ks r)) =
  "\{k}:\{joinNl (map rawKindKey ks)}>\{rawKindKey r};"
rawWorkerEntryKey k None = k

rawKindKey : RawKind -> String
rawKindKey RawWord = "w"
rawKindKey RawU64 = "u"
rawKindKey RawU32 = "i"
rawKindKey RawI32 = "s"
rawKindKey RawF64 = "d"
rawKindKey RawF64B = "b"

-- The emitter's static type for a value of runtime type [t].  The fixed-width
-- integers narrower than 64 bits are Int's tagged word.  `RTValue` is a word the
-- program states nothing about: arithmetic over it dispatches on the word's
-- runtime tag (`LTNum`), and every other site treats it as a word.
export
runtimeLTy : RuntimeType -> LTy
runtimeLTy RTInt = LTInt
runtimeLTy RTFloat = LTFloat
runtimeLTy RTBool = LTBool
runtimeLTy RTChar = LTChar
runtimeLTy RTString = LTStr
runtimeLTy RTUnit = LTUnit
runtimeLTy RTU64 = LTU64
runtimeLTy RTI64 = LTI64
runtimeLTy RTU32 = LTInt
runtimeLTy RTI32 = LTInt
runtimeLTy RTU16 = LTInt
runtimeLTy RTU8 = LTInt
runtimeLTy RTCon = LTCon
runtimeLTy RTValue = LTNum
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinNl" false) (mem "dedup" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "fieldNameToLTy" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "LTy"))))
(DFunDef false "fieldNameToLTy" ((PLit (LString "Float"))) (EApp (EVar "Some") (EVar "LTFloat")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "Bool"))) (EApp (EVar "Some") (EVar "LTBool")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "Int"))) (EApp (EVar "Some") (EVar "LTInt")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "Char"))) (EApp (EVar "Some") (EVar "LTChar")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "String"))) (EApp (EVar "Some") (EVar "LTStr")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "U64"))) (EApp (EVar "Some") (EVar "LTU64")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "I64"))) (EApp (EVar "Some") (EVar "LTI64")))
(DFunDef false "fieldNameToLTy" ((PVar "n")) (EIf (EApp (EVar "isTaggedFixedHead") (EVar "n")) (EApp (EVar "Some") (EVar "LTInt")) (EVar "None")))
(DData Public "LTy" () ((variant "LTInt" (ConPos)) (variant "LTFloat" (ConPos)) (variant "LTBool" (ConPos)) (variant "LTCon" (ConPos)) (variant "LTClosure" (ConPos)) (variant "LTStr" (ConPos)) (variant "LTUnit" (ConPos)) (variant "LTChar" (ConPos)) (variant "LTUnknown" (ConPos)) (variant "LTNum" (ConPos)) (variant "LTFloatU" (ConPos)) (variant "LTFloatS" (ConPos)) (variant "LTU64" (ConPos)) (variant "LTI64" (ConPos)) (variant "LTU64U" (ConPos)) (variant "LTU32U" (ConPos)) (variant "LTI32U" (ConPos))) ())
(DData Public "FnSig" () ((variant "FnSig" (ConPos (TyApp (TyCon "List") (TyCon "LTy")) (TyCon "LTy")))) ())
(DTypeSig true "isLocal" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLocal" ((PVar "env") (PVar "x")) (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env"))))
(DData Public "RawKind" () ((variant "RawWord" (ConPos)) (variant "RawU64" (ConPos)) (variant "RawU32" (ConPos)) (variant "RawI32" (ConPos)) (variant "RawF64" (ConPos)) (variant "RawF64B" (ConPos))) ())
(DData Public "RawWorker" () ((variant "RawWorker" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "RawKind")) (TyCon "RawKind")))) ())
(DTypeSig true "rawKindOfHead" (TyFun (TyCon "String") (TyCon "RawKind")))
(DFunDef false "rawKindOfHead" ((PLit (LString "U64"))) (EVar "RawU64"))
(DFunDef false "rawKindOfHead" ((PLit (LString "U32"))) (EVar "RawU32"))
(DFunDef false "rawKindOfHead" ((PLit (LString "I32"))) (EVar "RawI32"))
(DFunDef false "rawKindOfHead" (PWild) (EVar "RawWord"))
(DTypeSig true "rawKindOfStamp" (TyFun (TyCon "RuntimeType") (TyCon "RawKind")))
(DFunDef false "rawKindOfStamp" ((PCon "RTU64")) (EVar "RawU64"))
(DFunDef false "rawKindOfStamp" ((PCon "RTU32")) (EVar "RawU32"))
(DFunDef false "rawKindOfStamp" ((PCon "RTI32")) (EVar "RawI32"))
(DFunDef false "rawKindOfStamp" (PWild) (EVar "RawWord"))
(DTypeSig true "rawKindTy" (TyFun (TyCon "RawKind") (TyCon "String")))
(DFunDef false "rawKindTy" ((PCon "RawU32")) (ELit (LString "i32")))
(DFunDef false "rawKindTy" ((PCon "RawI32")) (ELit (LString "i32")))
(DFunDef false "rawKindTy" ((PCon "RawF64")) (ELit (LString "double")))
(DFunDef false "rawKindTy" ((PCon "RawF64B")) (ELit (LString "{ double, i64 }")))
(DFunDef false "rawKindTy" (PWild) (ELit (LString "i64")))
(DTypeSig true "isRawWord" (TyFun (TyCon "RawKind") (TyCon "Bool")))
(DFunDef false "isRawWord" ((PCon "RawWord")) (EVar "True"))
(DFunDef false "isRawWord" (PWild) (EVar "False"))
(DTypeSig true "isRawF64" (TyFun (TyCon "RawKind") (TyCon "Bool")))
(DFunDef false "isRawF64" ((PCon "RawF64")) (EVar "True"))
(DFunDef false "isRawF64" ((PCon "RawF64B")) (EVar "True"))
(DFunDef false "isRawF64" (PWild) (EVar "False"))
(DTypeSig true "isRaw32" (TyFun (TyCon "RawKind") (TyCon "Bool")))
(DFunDef false "isRaw32" ((PCon "RawU32")) (EVar "True"))
(DFunDef false "isRaw32" ((PCon "RawI32")) (EVar "True"))
(DFunDef false "isRaw32" (PWild) (EVar "False"))
(DTypeSig true "sameRawKind" (TyFun (TyCon "RawKind") (TyFun (TyCon "RawKind") (TyCon "Bool"))))
(DFunDef false "sameRawKind" ((PCon "RawWord") (PCon "RawWord")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawU64") (PCon "RawU64")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawU32") (PCon "RawU32")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawI32") (PCon "RawI32")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawF64") (PCon "RawF64")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawF64B") (PCon "RawF64B")) (EVar "True"))
(DFunDef false "sameRawKind" (PWild PWild) (EVar "False"))
(DTypeSig true "w32LocalLTy" (TyFun (TyCon "RawKind") (TyCon "LTy")))
(DFunDef false "w32LocalLTy" ((PCon "RawI32")) (EVar "LTI32U"))
(DFunDef false "w32LocalLTy" (PWild) (EVar "LTU32U"))
(DTypeSig true "isStrLTy" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isStrLTy" ((PCon "LTStr")) (EVar "True"))
(DFunDef false "isStrLTy" ((PCon "LTUnknown")) (EVar "True"))
(DFunDef false "isStrLTy" (PWild) (EVar "False"))
(DTypeSig true "isU64LTy" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isU64LTy" ((PCon "LTU64")) (EVar "True"))
(DFunDef false "isU64LTy" (PWild) (EVar "False"))
(DTypeSig true "isI64LTy" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isI64LTy" ((PCon "LTI64")) (EVar "True"))
(DFunDef false "isI64LTy" (PWild) (EVar "False"))
(DTypeSig true "isLTUnknown" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isLTUnknown" ((PCon "LTUnknown")) (EVar "True"))
(DFunDef false "isLTUnknown" (PWild) (EVar "False"))
(DTypeSig true "keepInEnv" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepInEnv" (PWild (PList)) (EListLit))
(DFunDef false "keepInEnv" ((PVar "env") (PCons (PVar "k") (PVar "rest"))) (EIf (EApp (EApp (EVar "envHasKey") (EVar "env")) (EVar "k")) (EBinOp "::" (EVar "k") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EVar "rest"))) (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EVar "rest"))))
(DTypeSig false "envHasKey" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "envHasKey" ((PVar "env") (PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "env")))
(DTypeSig true "envMergeL" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "envMergeL" ((PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "envMergeLKeys") (EApp (EVar "omKeys") (EVar "left"))) (EVar "left")) (EVar "right")))
(DTypeSig false "envMergeLKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "envMergeLKeys" ((PVar "xs0") (PVar "left") (PVar "right")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "right")) (clause ((PCons (PVar "k") (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "left")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "v")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "dedupS" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dedupS" ((PVar "xs")) (EApp (EVar "reverseL") (EApp (EVar "dedup") (EApp (EVar "reverseL") (EVar "xs")))))
(DData Public "DiscRep" () ((variant "RepAllImm" (ConPos)) (variant "RepAllBox" (ConPos)) (variant "RepTwoSplit" (ConPos (TyCon "String"))) (variant "RepMixed" (ConPos)) (variant "RepOption" (ConPos))) ())
(DTypeSig true "rawWorkerKey" (TyFun (TyApp (TyCon "OrdMap") (TyCon "RawWorker")) (TyCon "String")))
(DFunDef false "rawWorkerKey" ((PVar "m")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "rawWorkerEntryKey") (EVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))) (EApp (EVar "omKeys") (EVar "m")))))
(DTypeSig false "rawWorkerEntryKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "RawWorker")) (TyCon "String"))))
(DFunDef false "rawWorkerEntryKey" ((PVar "k") (PCon "Some" (PCon "RawWorker" PWild (PVar "ks") (PVar "r")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "rawKindKey")) (EVar "ks"))))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EVar "rawKindKey") (EVar "r")))) (ELit (LString ";"))))
(DFunDef false "rawWorkerEntryKey" ((PVar "k") (PCon "None")) (EVar "k"))
(DTypeSig false "rawKindKey" (TyFun (TyCon "RawKind") (TyCon "String")))
(DFunDef false "rawKindKey" ((PCon "RawWord")) (ELit (LString "w")))
(DFunDef false "rawKindKey" ((PCon "RawU64")) (ELit (LString "u")))
(DFunDef false "rawKindKey" ((PCon "RawU32")) (ELit (LString "i")))
(DFunDef false "rawKindKey" ((PCon "RawI32")) (ELit (LString "s")))
(DFunDef false "rawKindKey" ((PCon "RawF64")) (ELit (LString "d")))
(DFunDef false "rawKindKey" ((PCon "RawF64B")) (ELit (LString "b")))
(DTypeSig true "runtimeLTy" (TyFun (TyCon "RuntimeType") (TyCon "LTy")))
(DFunDef false "runtimeLTy" ((PCon "RTInt")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTFloat")) (EVar "LTFloat"))
(DFunDef false "runtimeLTy" ((PCon "RTBool")) (EVar "LTBool"))
(DFunDef false "runtimeLTy" ((PCon "RTChar")) (EVar "LTChar"))
(DFunDef false "runtimeLTy" ((PCon "RTString")) (EVar "LTStr"))
(DFunDef false "runtimeLTy" ((PCon "RTUnit")) (EVar "LTUnit"))
(DFunDef false "runtimeLTy" ((PCon "RTU64")) (EVar "LTU64"))
(DFunDef false "runtimeLTy" ((PCon "RTI64")) (EVar "LTI64"))
(DFunDef false "runtimeLTy" ((PCon "RTU32")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTI32")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTU16")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTU8")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTCon")) (EVar "LTCon"))
(DFunDef false "runtimeLTy" ((PCon "RTValue")) (EVar "LTNum"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinNl" false) (mem "dedup" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "fieldNameToLTy" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "LTy"))))
(DFunDef false "fieldNameToLTy" ((PLit (LString "Float"))) (EApp (EVar "Some") (EVar "LTFloat")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "Bool"))) (EApp (EVar "Some") (EVar "LTBool")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "Int"))) (EApp (EVar "Some") (EVar "LTInt")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "Char"))) (EApp (EVar "Some") (EVar "LTChar")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "String"))) (EApp (EVar "Some") (EVar "LTStr")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "U64"))) (EApp (EVar "Some") (EVar "LTU64")))
(DFunDef false "fieldNameToLTy" ((PLit (LString "I64"))) (EApp (EVar "Some") (EVar "LTI64")))
(DFunDef false "fieldNameToLTy" ((PVar "n")) (EIf (EApp (EVar "isTaggedFixedHead") (EVar "n")) (EApp (EVar "Some") (EVar "LTInt")) (EVar "None")))
(DData Public "LTy" () ((variant "LTInt" (ConPos)) (variant "LTFloat" (ConPos)) (variant "LTBool" (ConPos)) (variant "LTCon" (ConPos)) (variant "LTClosure" (ConPos)) (variant "LTStr" (ConPos)) (variant "LTUnit" (ConPos)) (variant "LTChar" (ConPos)) (variant "LTUnknown" (ConPos)) (variant "LTNum" (ConPos)) (variant "LTFloatU" (ConPos)) (variant "LTFloatS" (ConPos)) (variant "LTU64" (ConPos)) (variant "LTI64" (ConPos)) (variant "LTU64U" (ConPos)) (variant "LTU32U" (ConPos)) (variant "LTI32U" (ConPos))) ())
(DData Public "FnSig" () ((variant "FnSig" (ConPos (TyApp (TyCon "List") (TyCon "LTy")) (TyCon "LTy")))) ())
(DTypeSig true "isLocal" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLocal" ((PVar "env") (PVar "x")) (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env"))))
(DData Public "RawKind" () ((variant "RawWord" (ConPos)) (variant "RawU64" (ConPos)) (variant "RawU32" (ConPos)) (variant "RawI32" (ConPos)) (variant "RawF64" (ConPos)) (variant "RawF64B" (ConPos))) ())
(DData Public "RawWorker" () ((variant "RawWorker" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "RawKind")) (TyCon "RawKind")))) ())
(DTypeSig true "rawKindOfHead" (TyFun (TyCon "String") (TyCon "RawKind")))
(DFunDef false "rawKindOfHead" ((PLit (LString "U64"))) (EVar "RawU64"))
(DFunDef false "rawKindOfHead" ((PLit (LString "U32"))) (EVar "RawU32"))
(DFunDef false "rawKindOfHead" ((PLit (LString "I32"))) (EVar "RawI32"))
(DFunDef false "rawKindOfHead" (PWild) (EVar "RawWord"))
(DTypeSig true "rawKindOfStamp" (TyFun (TyCon "RuntimeType") (TyCon "RawKind")))
(DFunDef false "rawKindOfStamp" ((PCon "RTU64")) (EVar "RawU64"))
(DFunDef false "rawKindOfStamp" ((PCon "RTU32")) (EVar "RawU32"))
(DFunDef false "rawKindOfStamp" ((PCon "RTI32")) (EVar "RawI32"))
(DFunDef false "rawKindOfStamp" (PWild) (EVar "RawWord"))
(DTypeSig true "rawKindTy" (TyFun (TyCon "RawKind") (TyCon "String")))
(DFunDef false "rawKindTy" ((PCon "RawU32")) (ELit (LString "i32")))
(DFunDef false "rawKindTy" ((PCon "RawI32")) (ELit (LString "i32")))
(DFunDef false "rawKindTy" ((PCon "RawF64")) (ELit (LString "double")))
(DFunDef false "rawKindTy" ((PCon "RawF64B")) (ELit (LString "{ double, i64 }")))
(DFunDef false "rawKindTy" (PWild) (ELit (LString "i64")))
(DTypeSig true "isRawWord" (TyFun (TyCon "RawKind") (TyCon "Bool")))
(DFunDef false "isRawWord" ((PCon "RawWord")) (EVar "True"))
(DFunDef false "isRawWord" (PWild) (EVar "False"))
(DTypeSig true "isRawF64" (TyFun (TyCon "RawKind") (TyCon "Bool")))
(DFunDef false "isRawF64" ((PCon "RawF64")) (EVar "True"))
(DFunDef false "isRawF64" ((PCon "RawF64B")) (EVar "True"))
(DFunDef false "isRawF64" (PWild) (EVar "False"))
(DTypeSig true "isRaw32" (TyFun (TyCon "RawKind") (TyCon "Bool")))
(DFunDef false "isRaw32" ((PCon "RawU32")) (EVar "True"))
(DFunDef false "isRaw32" ((PCon "RawI32")) (EVar "True"))
(DFunDef false "isRaw32" (PWild) (EVar "False"))
(DTypeSig true "sameRawKind" (TyFun (TyCon "RawKind") (TyFun (TyCon "RawKind") (TyCon "Bool"))))
(DFunDef false "sameRawKind" ((PCon "RawWord") (PCon "RawWord")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawU64") (PCon "RawU64")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawU32") (PCon "RawU32")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawI32") (PCon "RawI32")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawF64") (PCon "RawF64")) (EVar "True"))
(DFunDef false "sameRawKind" ((PCon "RawF64B") (PCon "RawF64B")) (EVar "True"))
(DFunDef false "sameRawKind" (PWild PWild) (EVar "False"))
(DTypeSig true "w32LocalLTy" (TyFun (TyCon "RawKind") (TyCon "LTy")))
(DFunDef false "w32LocalLTy" ((PCon "RawI32")) (EVar "LTI32U"))
(DFunDef false "w32LocalLTy" (PWild) (EVar "LTU32U"))
(DTypeSig true "isStrLTy" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isStrLTy" ((PCon "LTStr")) (EVar "True"))
(DFunDef false "isStrLTy" ((PCon "LTUnknown")) (EVar "True"))
(DFunDef false "isStrLTy" (PWild) (EVar "False"))
(DTypeSig true "isU64LTy" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isU64LTy" ((PCon "LTU64")) (EVar "True"))
(DFunDef false "isU64LTy" (PWild) (EVar "False"))
(DTypeSig true "isI64LTy" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isI64LTy" ((PCon "LTI64")) (EVar "True"))
(DFunDef false "isI64LTy" (PWild) (EVar "False"))
(DTypeSig true "isLTUnknown" (TyFun (TyCon "LTy") (TyCon "Bool")))
(DFunDef false "isLTUnknown" ((PCon "LTUnknown")) (EVar "True"))
(DFunDef false "isLTUnknown" (PWild) (EVar "False"))
(DTypeSig true "keepInEnv" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keepInEnv" (PWild (PList)) (EListLit))
(DFunDef false "keepInEnv" ((PVar "env") (PCons (PVar "k") (PVar "rest"))) (EIf (EApp (EApp (EVar "envHasKey") (EVar "env")) (EVar "k")) (EBinOp "::" (EVar "k") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EVar "rest"))) (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EVar "rest"))))
(DTypeSig false "envHasKey" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "envHasKey" ((PVar "env") (PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "env")))
(DTypeSig true "envMergeL" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "envMergeL" ((PVar "left") (PVar "right")) (EApp (EApp (EApp (EVar "envMergeLKeys") (EApp (EVar "omKeys") (EVar "left"))) (EVar "left")) (EVar "right")))
(DTypeSig false "envMergeLKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "envMergeLKeys" ((PVar "xs0") (PVar "left") (PVar "right")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "right")) (clause ((PCons (PVar "k") (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "left")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "v")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "dedupS" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dedupS" ((PVar "xs")) (EApp (EVar "reverseL") (EApp (EVar "dedup") (EApp (EVar "reverseL") (EVar "xs")))))
(DData Public "DiscRep" () ((variant "RepAllImm" (ConPos)) (variant "RepAllBox" (ConPos)) (variant "RepTwoSplit" (ConPos (TyCon "String"))) (variant "RepMixed" (ConPos)) (variant "RepOption" (ConPos))) ())
(DTypeSig true "rawWorkerKey" (TyFun (TyApp (TyCon "OrdMap") (TyCon "RawWorker")) (TyCon "String")))
(DFunDef false "rawWorkerKey" ((PVar "m")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "rawWorkerEntryKey") (EVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))) (EApp (EVar "omKeys") (EVar "m")))))
(DTypeSig false "rawWorkerEntryKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "RawWorker")) (TyCon "String"))))
(DFunDef false "rawWorkerEntryKey" ((PVar "k") (PCon "Some" (PCon "RawWorker" PWild (PVar "ks") (PVar "r")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "rawKindKey")) (EVar "ks"))))) (ELit (LString ">"))) (EApp (EVar "$core.display") (EApp (EVar "rawKindKey") (EVar "r")))) (ELit (LString ";"))))
(DFunDef false "rawWorkerEntryKey" ((PVar "k") (PCon "None")) (EVar "k"))
(DTypeSig false "rawKindKey" (TyFun (TyCon "RawKind") (TyCon "String")))
(DFunDef false "rawKindKey" ((PCon "RawWord")) (ELit (LString "w")))
(DFunDef false "rawKindKey" ((PCon "RawU64")) (ELit (LString "u")))
(DFunDef false "rawKindKey" ((PCon "RawU32")) (ELit (LString "i")))
(DFunDef false "rawKindKey" ((PCon "RawI32")) (ELit (LString "s")))
(DFunDef false "rawKindKey" ((PCon "RawF64")) (ELit (LString "d")))
(DFunDef false "rawKindKey" ((PCon "RawF64B")) (ELit (LString "b")))
(DTypeSig true "runtimeLTy" (TyFun (TyCon "RuntimeType") (TyCon "LTy")))
(DFunDef false "runtimeLTy" ((PCon "RTInt")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTFloat")) (EVar "LTFloat"))
(DFunDef false "runtimeLTy" ((PCon "RTBool")) (EVar "LTBool"))
(DFunDef false "runtimeLTy" ((PCon "RTChar")) (EVar "LTChar"))
(DFunDef false "runtimeLTy" ((PCon "RTString")) (EVar "LTStr"))
(DFunDef false "runtimeLTy" ((PCon "RTUnit")) (EVar "LTUnit"))
(DFunDef false "runtimeLTy" ((PCon "RTU64")) (EVar "LTU64"))
(DFunDef false "runtimeLTy" ((PCon "RTI64")) (EVar "LTI64"))
(DFunDef false "runtimeLTy" ((PCon "RTU32")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTI32")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTU16")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTU8")) (EVar "LTInt"))
(DFunDef false "runtimeLTy" ((PCon "RTCon")) (EVar "LTCon"))
(DFunDef false "runtimeLTy" ((PCon "RTValue")) (EVar "LTNum"))
