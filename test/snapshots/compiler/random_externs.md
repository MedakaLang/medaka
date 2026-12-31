# META
source_lines=164
stages=DESUGAR,MARK
# SOURCE
-- The random externs and their two streams: the oracle's, which starts from a fixed
-- state, and the running program's, seeded from MEDAKA_SEED or the system.

import eval.abort.{fmtSentinel}
import eval.performed_log.{asEvaluator}
import eval.splitmix.{u64Golden, u64Finalize}
import eval.value.{Value(..)}
import u64 as U64

-- The state of the oracle's stream: 0 until `setSeed n` makes it n.  From one state
-- the draws are those of a native binary (runtime/medaka_rt.c), bit for bit.
export
rngU64Ref : Ref U64
rngU64Ref = Ref 0

-- One SplitMix64 step: advance [ref] and return the finalized draw.
rngStep : Ref U64 -> U64
rngStep ref =
  let s = !ref + u64Golden
  ref := s
  u64Finalize s

export
rngDraw : Unit -> U64
rngDraw _ = rngStep rngU64Ref

-- randomInt lo hi (INCLUSIVE). Mirrors mdk_random_int (runtime/medaka_rt.c) and
-- $mdk_random_int (compiler/backend/wasm_preamble_random.mdk):
-- `lo > hi` answers `lo` without drawing, and every other span, up to the full
-- range's 2^63, draws `lo + below span`.  `below span` is mdk_bounded_draw:
-- mask each draw to the smallest `2^k - 1` covering `span - 1` (the top set bit
-- smeared down) and redraw while it is `>= span`; `span` is never 0.  The span
-- and the sum are computed in `U64`, so no 63-bit Int op is ever asked to hold
-- a value it cannot.
export
pRandomInt : (Unit -> <e> U64) -> Value e -> Value e -> <e> Value e
pRandomInt draw (VInt lo) (VInt hi)
  | hi < lo = VInt lo
  -- `lo + below span` lies in [lo, hi], so its signed 64-bit reading fits `Int`
  -- and bits 63 and 62 agree: the low 63 bits are the number.
  | otherwise =
    VInt (U64.toIntTruncating (loU + below (U64.truncate hi - loU + 1)))
  where
    loU = U64.truncate lo

    below span =
      let mask =
        fold
          (m s => U64.bitOr m (U64.shiftRight m s))
          (span - 1)
          [1, 2, 4, 8, 16, 32]
      let go _ =
        let v = U64.bitAnd (draw ()) mask
        if v < span then v else go ()
      go ()
pRandomInt _ _ _ = panic "randomInt: expected Int Int"

export
pRandomBool : (Unit -> <e> U64) -> Value e -> <e> Value e
pRandomBool draw _ = VBool (U64.bitAnd (draw ()) 1 == 1)

export
pRandomFloat : (Unit -> <e> U64) -> Value e -> <e> Value e
pRandomFloat draw _ =
  -- 2^53, one more than the greatest 53-bit draw.
  let bits = U64.toIntTruncating (U64.shiftRight (draw ()) 11)
  VFloat (intToFloat bits * (1.0 / intToFloat 9007199254740992) * 2.0 - 1.0)

-- randomChar is the bounded draw of `randomInt 0 94`, shifted to start at 32;
-- it mirrors mdk_random_char (runtime/medaka_rt.c) and $mdk_random_char
-- (compiler/backend/wasm_preamble_random.mdk).
export
pRandomChar : (Unit -> <e> U64) -> Value e -> <e> Value e
pRandomChar draw _ = match pRandomInt draw (VInt 0) (VInt 94)
  VInt n => VChar (charToStr (charFromCodeUnsafe (32 + n)))
  _ => panic "randomChar: expected Int"

charFromCodeUnsafe : Int -> Char
-- `prop_runner` keeps the same helper: its stream is its own.
-- lint-disable-next-line rule-duplicate-body
charFromCodeUnsafe n = optionOr ' ' (charFromCode n)

export
pSetSeed : Ref U64 -> Value e -> <e> Value e
pSetSeed ref (VInt seed) =
  ref := U64.truncate seed
  VUnit
pSetSeed _ _ = panic "setSeed: expected Int"

export
pRandomState : Ref U64 -> Value e -> <e> Value e
pRandomState ref _ =
  let state = !ref
  VU64
    (U64.toIntTruncating (U64.shiftRight state 32))
    (U64.toIntTruncating (U64.bitAnd state 0xFFFFFFFF))

export
pRestoreRandomState : Ref U64 -> Value e -> <e> Value e
pRestoreRandomState ref (VU64 hi lo) =
  ref := U64.bitOr (U64.shiftLeft (U64.truncate hi) 32) (U64.truncate lo)
  VUnit
pRestoreRandomState _ _ = panic "restoreRandomState: expected U64"

-- The program's own SplitMix64 stream, separate from the oracle's `rngU64Ref`;
-- `medaka run`, `medaka test` and `medaka repl` draw from it. Until
-- `setSeed` / `restoreRandomState` seeds it, the first draw (or `randomState`)
-- seeds it from MEDAKA_SEED when set, else from OS entropy. A malformed
-- MEDAKA_SEED panics, unlocated as on native, rather than using entropy.
export
runRngRef : Ref U64
runRngRef = Ref 0

runRngSeeded : Ref Bool
runRngSeeded = Ref False

runRngEnsure : Unit -> <Env, FileWrite, Rand | e> Unit
runRngEnsure _ =
  if !runRngSeeded then
    ()
  else
    let seed = match asEvaluator (_ => getEnv "MEDAKA_SEED")
      Some text => match stringToInt text
        Some n => U64.truncate n
        None =>
          panic
            "\{fmtSentinel}runtime error [E-PANIC]: MEDAKA_SEED must be a decimal integer"
      None => entropyU64 ()
    runRngRef := seed
    runRngSeeded := True

entropyU64 : Unit -> <Rand | e> U64
entropyU64 _ =
  fold
    (acc b => U64.bitOr (U64.shiftLeft acc 8) (U64.truncate b))
    0
    (toList (osEntropyBytes 8))

export
runRngDraw : Unit -> <Env, FileWrite, Rand | e> U64
runRngDraw _ =
  runRngEnsure ()
  rngStep runRngRef

-- Seeds the program stream with [n] before the first draw (`medaka test` picks
-- one seed per invocation and hands the same one to every engine).
export
seedRunRng : Int -> Unit
seedRunRng n =
  runRngRef := U64.truncate n
  runRngSeeded := True

export
runSeeds : (Value e -> <e> Value e) -> Value e -> <e> Value e
runSeeds f v =
  let r = f v
  runRngSeeded := True
  r

export
runRandomState : Value e -> <Env, FileWrite, Rand | e> Value e
runRandomState v =
  runRngEnsure ()
  pRandomState runRngRef v
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "fmtSentinel" false))))
(DUse false (UseGroup ("eval" "performed_log") ((mem "asEvaluator" false))))
(DUse false (UseGroup ("eval" "splitmix") ((mem "u64Golden" false) (mem "u64Finalize" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig true "rngU64Ref" (TyApp (TyCon "Ref") (TyCon "U64")))
(DFunDef false "rngU64Ref" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "rngStep" (TyFun (TyApp (TyCon "Ref") (TyCon "U64")) (TyCon "U64")))
(DFunDef false "rngStep" ((PVar "ref")) (EBlock (DoLet false false (PVar "s") (EBinOp "+" (EUnOp "!" (EVar "ref")) (EVar "u64Golden"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ref")) (EVar "s"))) (DoExpr (EApp (EVar "u64Finalize") (EVar "s")))))
(DTypeSig true "rngDraw" (TyFun (TyCon "Unit") (TyCon "U64")))
(DFunDef false "rngDraw" (PWild) (EApp (EVar "rngStep") (EVar "rngU64Ref")))
(DTypeSig true "pRandomInt" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "U64"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pRandomInt" ((PVar "draw") (PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi"))) (ELetGroup ((lgb "loU" (clause () (EApp (EVar "U64.truncate") (EVar "lo")))) (lgb "below" (clause ((PVar "span")) (EBlock (DoLet false false (PVar "mask") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "s")) (EApp (EApp (EVar "U64.bitOr") (EVar "m")) (EApp (EApp (EVar "U64.shiftRight") (EVar "m")) (EVar "s"))))) (EBinOp "-" (EVar "span") (ELit (LInt 1)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 8)) (ELit (LInt 16)) (ELit (LInt 32))))) (DoLet false true (PVar "go") (ELam (PWild) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "U64.bitAnd") (EApp (EVar "draw") (ELit LUnit))) (EVar "mask"))) (DoExpr (EIf (EBinOp "<" (EVar "v") (EVar "span")) (EVar "v") (EApp (EVar "go") (ELit LUnit))))))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))) (EIf (EBinOp "<" (EVar "hi") (EVar "lo")) (EApp (EVar "VInt") (EVar "lo")) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EApp (EVar "U64.toIntTruncating") (EBinOp "+" (EVar "loU") (EApp (EVar "below") (EBinOp "+" (EBinOp "-" (EApp (EVar "U64.truncate") (EVar "hi")) (EVar "loU")) (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "pRandomInt" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "randomInt: expected Int Int"))))
(DTypeSig true "pRandomBool" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "U64"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRandomBool" ((PVar "draw") PWild) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EVar "U64.bitAnd") (EApp (EVar "draw") (ELit LUnit))) (ELit (LInt 1))) (ELit (LInt 1)))))
(DTypeSig true "pRandomFloat" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "U64"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRandomFloat" ((PVar "draw") PWild) (EBlock (DoLet false false (PVar "bits") (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.shiftRight") (EApp (EVar "draw") (ELit LUnit))) (ELit (LInt 11))))) (DoExpr (EApp (EVar "VFloat") (EBinOp "-" (EBinOp "*" (EBinOp "*" (EApp (EVar "intToFloat") (EVar "bits")) (EBinOp "/" (ELit (LFloat 1.0)) (EApp (EVar "intToFloat") (ELit (LInt 9007199254740992))))) (ELit (LFloat 2.0))) (ELit (LFloat 1.0)))))))
(DTypeSig true "pRandomChar" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "U64"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRandomChar" ((PVar "draw") PWild) (EMatch (EApp (EApp (EApp (EVar "pRandomInt") (EVar "draw")) (EApp (EVar "VInt") (ELit (LInt 0)))) (EApp (EVar "VInt") (ELit (LInt 94)))) (arm (PCon "VInt" (PVar "n")) () (EApp (EVar "VChar") (EApp (EVar "charToStr") (EApp (EVar "charFromCodeUnsafe") (EBinOp "+" (ELit (LInt 32)) (EVar "n")))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "randomChar: expected Int"))))))
(DTypeSig false "charFromCodeUnsafe" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "charFromCodeUnsafe" ((PVar "n")) (EApp (EApp (EVar "optionOr") (ELit (LChar " "))) (EApp (EVar "charFromCode") (EVar "n"))))
(DTypeSig true "pSetSeed" (TyFun (TyApp (TyCon "Ref") (TyCon "U64")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetSeed" ((PVar "ref") (PCon "VInt" (PVar "seed"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ref")) (EApp (EVar "U64.truncate") (EVar "seed")))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pSetSeed" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setSeed: expected Int"))))
(DTypeSig true "pRandomState" (TyFun (TyApp (TyCon "Ref") (TyCon "U64")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRandomState" ((PVar "ref") PWild) (EBlock (DoLet false false (PVar "state") (EUnOp "!" (EVar "ref"))) (DoExpr (EApp (EApp (EVar "VU64") (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.shiftRight") (EVar "state")) (ELit (LInt 32))))) (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.bitAnd") (EVar "state")) (ELit (LInt 4294967295))))))))
(DTypeSig true "pRestoreRandomState" (TyFun (TyApp (TyCon "Ref") (TyCon "U64")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRestoreRandomState" ((PVar "ref") (PCon "VU64" (PVar "hi") (PVar "lo"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ref")) (EApp (EApp (EVar "U64.bitOr") (EApp (EApp (EVar "U64.shiftLeft") (EApp (EVar "U64.truncate") (EVar "hi"))) (ELit (LInt 32)))) (EApp (EVar "U64.truncate") (EVar "lo"))))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pRestoreRandomState" (PWild PWild) (EApp (EVar "panic") (ELit (LString "restoreRandomState: expected U64"))))
(DTypeSig true "runRngRef" (TyApp (TyCon "Ref") (TyCon "U64")))
(DFunDef false "runRngRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "runRngSeeded" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "runRngSeeded" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "runRngEnsure" (TyFun (TyCon "Unit") (TyEffect ("Env" "FileWrite" "Rand") (Some "e") (TyCon "Unit"))))
(DFunDef false "runRngEnsure" (PWild) (EIf (EUnOp "!" (EVar "runRngSeeded")) (ELit LUnit) (EBlock (DoLet false false (PVar "seed") (EMatch (EApp (EVar "asEvaluator") (ELam (PWild) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED"))))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "stringToInt") (EVar "text")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "U64.truncate") (EVar "n"))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fmtSentinel"))) (ELit (LString "runtime error [E-PANIC]: MEDAKA_SEED must be a decimal integer"))))))) (arm (PCon "None") () (EApp (EVar "entropyU64") (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngRef")) (EVar "seed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngSeeded")) (EVar "True"))))))
(DTypeSig false "entropyU64" (TyFun (TyCon "Unit") (TyEffect ("Rand") (Some "e") (TyCon "U64"))))
(DFunDef false "entropyU64" (PWild) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EVar "U64.bitOr") (EApp (EApp (EVar "U64.shiftLeft") (EVar "acc")) (ELit (LInt 8)))) (EApp (EVar "U64.truncate") (EVar "b"))))) (ELit (LInt 0))) (EApp (EVar "toList") (EApp (EVar "osEntropyBytes") (ELit (LInt 8))))))
(DTypeSig true "runRngDraw" (TyFun (TyCon "Unit") (TyEffect ("Env" "FileWrite" "Rand") (Some "e") (TyCon "U64"))))
(DFunDef false "runRngDraw" (PWild) (EBlock (DoExpr (EApp (EVar "runRngEnsure") (ELit LUnit))) (DoExpr (EApp (EVar "rngStep") (EVar "runRngRef")))))
(DTypeSig true "seedRunRng" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "seedRunRng" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngRef")) (EApp (EVar "U64.truncate") (EVar "n")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngSeeded")) (EVar "True")))))
(DTypeSig true "runSeeds" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "runSeeds" ((PVar "f") (PVar "v")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "f") (EVar "v"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngSeeded")) (EVar "True"))) (DoExpr (EVar "r"))))
(DTypeSig true "runRandomState" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env" "FileWrite" "Rand") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "runRandomState" ((PVar "v")) (EBlock (DoExpr (EApp (EVar "runRngEnsure") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "pRandomState") (EVar "runRngRef")) (EVar "v")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "fmtSentinel" false))))
(DUse false (UseGroup ("eval" "performed_log") ((mem "asEvaluator" false))))
(DUse false (UseGroup ("eval" "splitmix") ((mem "u64Golden" false) (mem "u64Finalize" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig true "rngU64Ref" (TyApp (TyCon "Ref") (TyCon "U64")))
(DFunDef false "rngU64Ref" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "rngStep" (TyFun (TyApp (TyCon "Ref") (TyCon "U64")) (TyCon "U64")))
(DFunDef false "rngStep" ((PVar "ref")) (EBlock (DoLet false false (PVar "s") (EBinOp "+" (EUnOp "!" (EVar "ref")) (EVar "u64Golden"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ref")) (EVar "s"))) (DoExpr (EApp (EVar "u64Finalize") (EVar "s")))))
(DTypeSig true "rngDraw" (TyFun (TyCon "Unit") (TyCon "U64")))
(DFunDef false "rngDraw" (PWild) (EApp (EVar "rngStep") (EVar "rngU64Ref")))
(DTypeSig true "pRandomInt" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "U64"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pRandomInt" ((PVar "draw") (PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi"))) (ELetGroup ((lgb "loU" (clause () (EApp (EVar "U64.truncate") (EVar "lo")))) (lgb "below" (clause ((PVar "span")) (EBlock (DoLet false false (PVar "mask") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "s")) (EApp (EApp (EVar "U64.bitOr") (EVar "m")) (EApp (EApp (EVar "U64.shiftRight") (EVar "m")) (EVar "s"))))) (EBinOp "-" (EVar "span") (ELit (LInt 1)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 8)) (ELit (LInt 16)) (ELit (LInt 32))))) (DoLet false true (PVar "go") (ELam (PWild) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "U64.bitAnd") (EApp (EVar "draw") (ELit LUnit))) (EVar "mask"))) (DoExpr (EIf (EBinOp "<" (EVar "v") (EVar "span")) (EVar "v") (EApp (EVar "go") (ELit LUnit))))))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))) (EIf (EBinOp "<" (EVar "hi") (EVar "lo")) (EApp (EVar "VInt") (EVar "lo")) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EApp (EVar "U64.toIntTruncating") (EBinOp "+" (EVar "loU") (EApp (EVar "below") (EBinOp "+" (EBinOp "-" (EApp (EVar "U64.truncate") (EVar "hi")) (EVar "loU")) (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "pRandomInt" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "randomInt: expected Int Int"))))
(DTypeSig true "pRandomBool" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "U64"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRandomBool" ((PVar "draw") PWild) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EVar "U64.bitAnd") (EApp (EVar "draw") (ELit LUnit))) (ELit (LInt 1))) (ELit (LInt 1)))))
(DTypeSig true "pRandomFloat" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "U64"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRandomFloat" ((PVar "draw") PWild) (EBlock (DoLet false false (PVar "bits") (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.shiftRight") (EApp (EVar "draw") (ELit LUnit))) (ELit (LInt 11))))) (DoExpr (EApp (EVar "VFloat") (EBinOp "-" (EBinOp "*" (EBinOp "*" (EApp (EVar "intToFloat") (EVar "bits")) (EBinOp "/" (ELit (LFloat 1.0)) (EApp (EVar "intToFloat") (ELit (LInt 9007199254740992))))) (ELit (LFloat 2.0))) (ELit (LFloat 1.0)))))))
(DTypeSig true "pRandomChar" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "U64"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRandomChar" ((PVar "draw") PWild) (EMatch (EApp (EApp (EApp (EVar "pRandomInt") (EVar "draw")) (EApp (EVar "VInt") (ELit (LInt 0)))) (EApp (EVar "VInt") (ELit (LInt 94)))) (arm (PCon "VInt" (PVar "n")) () (EApp (EVar "VChar") (EApp (EVar "charToStr") (EApp (EVar "charFromCodeUnsafe") (EBinOp "+" (ELit (LInt 32)) (EVar "n")))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "randomChar: expected Int"))))))
(DTypeSig false "charFromCodeUnsafe" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "charFromCodeUnsafe" ((PVar "n")) (EApp (EApp (EVar "optionOr") (ELit (LChar " "))) (EApp (EVar "charFromCode") (EVar "n"))))
(DTypeSig true "pSetSeed" (TyFun (TyApp (TyCon "Ref") (TyCon "U64")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetSeed" ((PVar "ref") (PCon "VInt" (PVar "seed"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ref")) (EApp (EVar "U64.truncate") (EVar "seed")))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pSetSeed" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setSeed: expected Int"))))
(DTypeSig true "pRandomState" (TyFun (TyApp (TyCon "Ref") (TyCon "U64")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRandomState" ((PVar "ref") PWild) (EBlock (DoLet false false (PVar "state") (EUnOp "!" (EVar "ref"))) (DoExpr (EApp (EApp (EVar "VU64") (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.shiftRight") (EVar "state")) (ELit (LInt 32))))) (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.bitAnd") (EVar "state")) (ELit (LInt 4294967295))))))))
(DTypeSig true "pRestoreRandomState" (TyFun (TyApp (TyCon "Ref") (TyCon "U64")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRestoreRandomState" ((PVar "ref") (PCon "VU64" (PVar "hi") (PVar "lo"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ref")) (EApp (EApp (EVar "U64.bitOr") (EApp (EApp (EVar "U64.shiftLeft") (EApp (EVar "U64.truncate") (EVar "hi"))) (ELit (LInt 32)))) (EApp (EVar "U64.truncate") (EVar "lo"))))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pRestoreRandomState" (PWild PWild) (EApp (EVar "panic") (ELit (LString "restoreRandomState: expected U64"))))
(DTypeSig true "runRngRef" (TyApp (TyCon "Ref") (TyCon "U64")))
(DFunDef false "runRngRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "runRngSeeded" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "runRngSeeded" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "runRngEnsure" (TyFun (TyCon "Unit") (TyEffect ("Env" "FileWrite" "Rand") (Some "e") (TyCon "Unit"))))
(DFunDef false "runRngEnsure" (PWild) (EIf (EUnOp "!" (EVar "runRngSeeded")) (ELit LUnit) (EBlock (DoLet false false (PVar "seed") (EMatch (EApp (EVar "asEvaluator") (ELam (PWild) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SEED"))))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "stringToInt") (EVar "text")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "U64.truncate") (EVar "n"))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fmtSentinel"))) (ELit (LString "runtime error [E-PANIC]: MEDAKA_SEED must be a decimal integer"))))))) (arm (PCon "None") () (EApp (EVar "entropyU64") (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngRef")) (EVar "seed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngSeeded")) (EVar "True"))))))
(DTypeSig false "entropyU64" (TyFun (TyCon "Unit") (TyEffect ("Rand") (Some "e") (TyCon "U64"))))
(DFunDef false "entropyU64" (PWild) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EVar "U64.bitOr") (EApp (EApp (EVar "U64.shiftLeft") (EVar "acc")) (ELit (LInt 8)))) (EApp (EVar "U64.truncate") (EVar "b"))))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EApp (EVar "osEntropyBytes") (ELit (LInt 8))))))
(DTypeSig true "runRngDraw" (TyFun (TyCon "Unit") (TyEffect ("Env" "FileWrite" "Rand") (Some "e") (TyCon "U64"))))
(DFunDef false "runRngDraw" (PWild) (EBlock (DoExpr (EApp (EVar "runRngEnsure") (ELit LUnit))) (DoExpr (EApp (EVar "rngStep") (EVar "runRngRef")))))
(DTypeSig true "seedRunRng" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "seedRunRng" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngRef")) (EApp (EVar "U64.truncate") (EVar "n")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngSeeded")) (EVar "True")))))
(DTypeSig true "runSeeds" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "runSeeds" ((PVar "f") (PVar "v")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "f") (EVar "v"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runRngSeeded")) (EVar "True"))) (DoExpr (EVar "r"))))
(DTypeSig true "runRandomState" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("Env" "FileWrite" "Rand") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "runRandomState" ((PVar "v")) (EBlock (DoExpr (EApp (EVar "runRngEnsure") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "pRandomState") (EVar "runRngRef")) (EVar "v")))))
