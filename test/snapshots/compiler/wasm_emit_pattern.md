# META
source_lines=362
stages=DESUGAR,MARK
# SOURCE
-- Patterns: the instructions that test a value against one and bind its variables.

import backend.wasm_demand.{Env, envEmpty}
import backend.wasm_demand as WD
import frontend.ast.{BinderId(..), Lit(..), Pat(..)}
import support.util.{listLen}
import backend.emit_support.{rngBound}
import backend.wasm_emit_lines.{gname}
import backend.wasm_emit_params.{WParam(..), wParamId, zipPats}
import backend.wasm_emit_prog.{Prog(..)}
import backend.wasm_emit_gaps.{gapLP, gapOr, ptag}
import backend.wasm_emit_registry.{typeNameW}
import backend.wasm_emit_calls.{rtCallW, unboxIntW}
import backend.wasm_emit_ctors.{
  ctorArity, ctorOrdinal, ctorStructName, tupleCtorName
}
import backend.wasm_emit_literals.{emitLitRef, floatLitOperands}
import backend.wasm_emit_switch.{ctorTestW}

-- Each plain parameter copied from its Wasm parameter to its own local, unless it is
-- named by it already (`clauseParamNames`).
export
bindParamAliases : Prog -> List Pat -> List WParam -> List String
bindParamAliases prog pats params =
  flatMap (aliasOne prog) (zipPats pats params)

aliasOne : Prog -> (Pat, WParam) -> List String
aliasOne _ (PVar x _ _, a) =
  if wParamId a == gname x then
    []
  else
    ["local.get $" ++ wParamId a, "local.set $" ++ gname x]
aliasOne _ (PWild, _) = []
aliasOne prog _ = gapLP prog "ref-mode: non-plain param in fast-path alias"

-- The clause's patterns against the parameters: the tests, each of which leaves
-- [clLabel] where it fails, the instructions that bind the names, and the scope after
-- them.
export
clausePatCodeEnv : Prog ->
  Env ->
  List Pat ->
  List WParam ->
  String ->
  (List String, List String, Env)
clausePatCodeEnv prog baseEnv pats params clLabel =
  clausePatGo prog (zipPats pats params) clLabel [] [] baseEnv

clausePatGo : Prog ->
  List (Pat, WParam) ->
  String ->
  List String ->
  List String ->
  Env ->
  (List String, List String, Env)
clausePatGo prog xs0 clLabel tAcc0 bAcc0 env0 = go xs0 tAcc0 bAcc0 env0
  where
    go [] tAcc bAcc env = (tAcc, bAcc, env)
    go ((pat, a) :: rest) tAcc bAcc env =
      let occ = ["local.get $" ++ wParamId a]
      let (t, b, env2) = patTestBind prog pat occ clLabel env
      -- Bound: one step per clause parameter, bounded by the clause arity.
      -- lint-disable-next-line rule-accumulator-append
      go rest (tAcc ++ t) (bAcc ++ b) env2

-- the same for one pattern against the value [occ] pushes, once a test and once a name
export
patTestBind : Prog ->
  Pat ->
  List String ->
  String ->
  Env ->
  (List String, List String, Env)
patTestBind prog pat0 occ0 clLabel env0 = go pat0 occ0 env0
  where
    go PWild _occ env = ([], [], env)
    go (PVar x _ bid) occ env =
      ([], occ ++ ["local.set $" ++ gname x], envBind x bid env)
    -- compared as i64: an Int past 2^30 is boxed, and is no i32 constant
    go (PLit (LInt n)) occ env = (
      occ
        ++ [
          unboxIntW prog,
          "i64.const " ++ intToString n,
          "i64.ne",
          "br_if " ++ clLabel,
        ],
      [],
      env,
    )
    go (PLit (LBool b)) occ env = (
      occ
        ++ [
          "ref.cast (ref i31)",
          "i31.get_u",
          "i32.const " ++ (if b then "1" else "0"),
          "i32.ne",
          "br_if " ++ clLabel,
        ],
      [],
      env,
    )
    -- the one value of its type
    go (PLit LUnit) _occ env = ([], [], env)
    go (PLit (LChar c)) occ env = (
      occ
        ++ [
          "ref.cast (ref i31)",
          "i31.get_u",
          "i32.const "
            ++ intToString (charCode (arrayGetUnsafe 0 (stringToChars c))),
          "i32.ne",
          "br_if " ++ clLabel,
        ],
      [],
      env,
    )
    go (PLit (LString s)) occ env =
      let cmpSuffix = [
        rtCallW prog "mdk_str_eq" 2,
        "i32.eqz",
        "br_if " ++ clLabel,
      ]
      (
        occ
          ++ ["ref.cast (ref $str)"]
          ++ emitLitRef prog (LString s)
          ++ cmpSuffix,
        [],
        env,
      )
    go (PLit (LFloat f)) occ env = (
      occ ++ floatLitOperands f ++ ["f64.ne", "br_if " ++ clLabel],
      [],
      env,
    )
    -- each field's own test comes before the cast that reads it (`bindConFields` only
    -- binds, and would cast a cell of another constructor)
    go (PCon c _ args) occ env =
      let ctest =
        ctorTestW
            prog
            occ
            (ctorOrdinal prog c)
            (ctorArity prog c)
            (ctorStructName c)
          ++ ["i32.eqz", "br_if " ++ clLabel]
      let (ft, fb, env2) = patTestBindCon prog c args occ clLabel env 0
      (ctest ++ ft, fb, env2)
    go (PAs x _ bid p) occ env =
      let setX = occ ++ ["local.set $" ++ gname x]
      let (t, b, env2) = go p occ (envBind x bid env)
      (t, setX ++ b, env2)
    go (PCons h t) occ env =
      let consTest =
        occ ++ ["ref.test (ref $C_Cons)", "i32.eqz", "br_if " ++ clLabel]
      let hSnip = occ ++ ["ref.cast (ref $C_Cons)", "struct.get $C_Cons 1"]
      let tSnip = occ ++ ["ref.cast (ref $C_Cons)", "struct.get $C_Cons 2"]
      let (ht, hb, env2) = go h hSnip env
      let (tt, tb, env3) = go t tSnip env2
      (consTest ++ ht ++ tt, hb ++ tb, env3)
    go (PList ps) occ env = patTestBindList prog ps occ clLabel env
    go (PTuple ps) occ env =
      patTestBindTuple prog (tupleCtorName (listLen ps)) ps occ clLabel env 0
    -- The decision tree treats a range as a wildcard and marks its arm as guarded, so this
    -- is the only place the bounds are compared.  One signed comparison serves Int and
    -- Char.
    go (PRng lo hi incl) occ env = (
      rngCmpW prog occ (rngBound lo) "i64.lt_s" clLabel
        ++ rngCmpW
          prog
          occ
          (rngBound hi)
          (if incl then "i64.gt_s" else "i64.ge_s")
          clLabel,
      [],
      env,
    )
    go other _occ _env = gapOr
      prog
      ("ref-mode: unsupported clause parameter pattern " ++ ptag other)
      ([], [], envEmpty)

-- out through [clLabel] where the value compares [cmp] to [bound], as i64: a bound may be
-- past 2^30
rngCmpW : Prog -> List String -> Int -> String -> String -> List String
rngCmpW prog occ bound cmp clLabel =
  occ
    ++ [
      unboxIntW prog,
      "i64.const " ++ intToString bound,
      cmp,
      "br_if " ++ clLabel,
    ]

-- a list of fixed length: a `Cons` for each element, then `Nil`
patTestBindList : Prog ->
  List Pat ->
  List String ->
  String ->
  Env ->
  (List String, List String, Env)
patTestBindList prog ps0 occ0 clLabel env0 = go ps0 occ0 env0
  where
    go [] occ env = (
      occ ++ ["ref.test (ref $C_Cons)", "br_if " ++ clLabel],
      [],
      env,
    )
    go (p :: ps) occ env =
      let consTest =
        occ ++ ["ref.test (ref $C_Cons)", "i32.eqz", "br_if " ++ clLabel]
      let hSnip = occ ++ ["ref.cast (ref $C_Cons)", "struct.get $C_Cons 1"]
      let tSnip = occ ++ ["ref.cast (ref $C_Cons)", "struct.get $C_Cons 2"]
      let (ht, hb, env2) = patTestBind prog p hSnip clLabel env
      let (tt, tb, env3) = go ps tSnip env2
      (consTest ++ ht ++ tt, hb ++ tb, env3)

patTestBindTuple : Prog ->
  String ->
  List Pat ->
  List String ->
  String ->
  Env ->
  Int ->
  (List String, List String, Env)
patTestBindTuple prog tc xs0 occ clLabel env0 i0 = go xs0 env0 i0
  where
    go [] env _ = ([], [], env)
    go (p :: rest) env i =
      let fieldSnip =
        occ
          ++ [
            "ref.cast (ref $" ++ typeNameW prog (ctorStructName tc) ++ ")",
            "struct.get $\{typeNameW prog (ctorStructName tc)} \{intToString (i + 1)}",
          ]
      let (ft, fb, env2) = patTestBind prog p fieldSnip clLabel env
      let (rt, rb, env3) = go rest env2 (i + 1)
      (ft ++ rt, fb ++ rb, env3)

patTestBindCon : Prog ->
  String ->
  List Pat ->
  List String ->
  String ->
  Env ->
  Int ->
  (List String, List String, Env)
patTestBindCon prog c xs0 occ clLabel env0 i0 = go xs0 env0 i0
  where
    go [] env _ = ([], [], env)
    go (p :: rest) env i =
      let fieldSnip =
        occ
          ++ [
            "ref.cast (ref $" ++ typeNameW prog (ctorStructName c) ++ ")",
            "struct.get $\{typeNameW prog (ctorStructName c)} \{intToString (i + 1)}",
          ]
      let (ft, fb, env2) = patTestBind prog p fieldSnip clLabel env
      let (rt, rb, env3) = go rest env2 (i + 1)
      (ft ++ rt, fb ++ rb, env3)

-- Every static numeric fact this emitter acts on is a binder's published
-- runtime type (`DeclFacts.factBinders`), found through the binder's `BinderId`
-- ordinal.  A reference is a name, and the names in `env` are unique only among
-- NESTED binders (`uniqueBinders`): two sibling arms may bind `x` at different
-- types.  So `env` maps each name to the binder it currently denotes
-- (`envBind`), scoped exactly as the name is: an inner binding replaces the
-- outer one in its own scope only.  A fact is never stored under a name.

-- [env] extended with the stamped binder [x]
export
envBind : String -> BinderId -> Env -> Env
envBind = WD.envBind

-- the instructions that bind a pattern's names to the value [v] pushes, and the scope
-- with them
export
bindPatRef : Prog -> Env -> Pat -> List String -> (List String, Env)
bindPatRef _prog env PWild _v = ([], env)
bindPatRef _prog env (PLit _) _v = ([], env)
bindPatRef _prog env (PVar x _ bid) v =
  (v ++ ["local.set $" ++ gname x], envBind x bid env)
bindPatRef prog env (PCon c _ args) v = bindConFields prog env c args v
bindPatRef prog env (PCons h t) v =
  let hSnip = v ++ ["ref.cast (ref $C_Cons)", "struct.get $C_Cons 1"]
  let tSnip = v ++ ["ref.cast (ref $C_Cons)", "struct.get $C_Cons 2"]
  let (hb, env2) = bindPatRef prog env h hSnip
  let (tb, env3) = bindPatRef prog env2 t tSnip
  (hb ++ tb, env3)
bindPatRef prog env (PList ps) v = bindListPat prog env ps v
bindPatRef prog env (PTuple ps) v =
  bindTupleFields prog env (tupleCtorName (listLen ps)) ps v 0
bindPatRef prog env (PAs x _ bid p) v =
  let setX = v ++ ["local.set $" ++ gname x]
  let (inner, env2) = bindPatRef prog (envBind x bid env) p v
  (setX ++ inner, env2)
bindPatRef prog _env other _v = gapOr
  prog
  ("ref-mode: unsupported pattern in match arm (variable / wildcard / constructor / literal): "
    ++ ptag other)
  ([], envEmpty)

-- a list of fixed length, which the decision tree has already measured
bindListPat : Prog -> Env -> List Pat -> List String -> (List String, Env)
bindListPat _ env [] _ = ([], env)
bindListPat prog env (p :: ps) v =
  let hSnip = v ++ ["ref.cast (ref $C_Cons)", "struct.get $C_Cons 1"]
  let tSnip = v ++ ["ref.cast (ref $C_Cons)", "struct.get $C_Cons 2"]
  let (hb, env2) = bindPatRef prog env p hSnip
  let (tb, env3) = bindListPat prog env2 ps tSnip
  (hb ++ tb, env3)

bindTupleFields : Prog ->
  Env ->
  String ->
  List Pat ->
  List String ->
  Int ->
  (List String, Env)
bindTupleFields prog env0 tc xs0 v i0 = go env0 xs0 i0
  where
    go env [] _ = ([], env)
    go env (p :: rest) i =
      let fieldSnippet =
        v
          ++ [
            "ref.cast (ref $" ++ typeNameW prog (ctorStructName tc) ++ ")",
            "struct.get $\{typeNameW prog (ctorStructName tc)} \{intToString (i + 1)}",
          ]
      let (cur, env2) = bindPatRef prog env p fieldSnippet
      let (more, env3) = go env2 rest (i + 1)
      (cur ++ more, env3)

bindConFields : Prog ->
  Env ->
  String ->
  List Pat ->
  List String ->
  (List String, Env)
bindConFields prog env c args v = bindConFieldsGo prog env c args v 0

bindConFieldsGo : Prog ->
  Env ->
  String ->
  List Pat ->
  List String ->
  Int ->
  (List String, Env)
bindConFieldsGo prog env0 c xs0 v i0 = go env0 xs0 i0
  where
    go env [] _ = ([], env)
    go env (p :: rest) i =
      let fieldSnippet =
        v
          ++ [
            "ref.cast (ref $" ++ typeNameW prog (ctorStructName c) ++ ")",
            "struct.get $\{typeNameW prog (ctorStructName c)} \{intToString (i + 1)}",
          ]
      let (cur, env2) = bindPatRef prog env p fieldSnippet
      let (more, env3) = go env2 rest (i + 1)
      (cur ++ more, env3)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "envEmpty" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "rngBound" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "wParamId" false) (mem "zipPats" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false) (mem "gapOr" false) (mem "ptag" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false) (mem "unboxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "ctorArity" false) (mem "ctorOrdinal" false) (mem "ctorStructName" false) (mem "tupleCtorName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "emitLitRef" false) (mem "floatLitOperands" false))))
(DUse false (UseGroup ("backend" "wasm_emit_switch") ((mem "ctorTestW" false))))
(DTypeSig true "bindParamAliases" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bindParamAliases" ((PVar "prog") (PVar "pats") (PVar "params")) (EApp (EApp (EVar "flatMap") (EApp (EVar "aliasOne") (EVar "prog"))) (EApp (EApp (EVar "zipPats") (EVar "pats")) (EVar "params"))))
(DTypeSig false "aliasOne" (TyFun (TyCon "Prog") (TyFun (TyTuple (TyCon "Pat") (TyCon "WParam")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aliasOne" (PWild (PTuple (PCon "PVar" (PVar "x") PWild PWild) (PVar "a"))) (EIf (EBinOp "==" (EApp (EVar "wParamId") (EVar "a")) (EApp (EVar "gname") (EVar "x"))) (EListLit) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EVar "a"))) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x"))))))
(DFunDef false "aliasOne" (PWild (PTuple (PCon "PWild") PWild)) (EListLit))
(DFunDef false "aliasOne" ((PVar "prog") PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "ref-mode: non-plain param in fast-path alias"))))
(DTypeSig true "clausePatCodeEnv" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "clausePatCodeEnv" ((PVar "prog") (PVar "baseEnv") (PVar "pats") (PVar "params") (PVar "clLabel")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "clausePatGo") (EVar "prog")) (EApp (EApp (EVar "zipPats") (EVar "pats")) (EVar "params"))) (EVar "clLabel")) (EListLit)) (EListLit)) (EVar "baseEnv")))
(DTypeSig false "clausePatGo" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyCon "WParam"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "clausePatGo" ((PVar "prog") (PVar "xs0") (PVar "clLabel") (PVar "tAcc0") (PVar "bAcc0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "tAcc") (PVar "bAcc") (PVar "env")) (ETuple (EVar "tAcc") (EVar "bAcc") (EVar "env"))) (clause ((PCons (PTuple (PVar "pat") (PVar "a")) (PVar "rest")) (PVar "tAcc") (PVar "bAcc") (PVar "env")) (EBlock (DoLet false false (PVar "occ") (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EVar "a"))))) (DoLet false false (PTuple (PVar "t") (PVar "b") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "pat")) (EVar "occ")) (EVar "clLabel")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "++" (EVar "tAcc") (EVar "t"))) (EBinOp "++" (EVar "bAcc") (EVar "b"))) (EVar "env2"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "tAcc0")) (EVar "bAcc0")) (EVar "env0"))))
(DTypeSig true "patTestBind" (TyFun (TyCon "Prog") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "patTestBind" ((PVar "prog") (PVar "pat0") (PVar "occ0") (PVar "clLabel") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PCon "PWild") (PVar "_occ") (PVar "env")) (ETuple (EListLit) (EListLit) (EVar "env"))) (clause ((PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "occ") (PVar "env")) (ETuple (EListLit) (EBinOp "++" (EVar "occ") (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x"))))) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env")))) (clause ((PCon "PLit" (PCon "LInt" (PVar "n"))) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EVar "occ") (EListLit (EApp (EVar "unboxIntW") (EVar "prog")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "i64.ne")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCon "PLit" (PCon "LBool" (PVar "b"))) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")) (EBinOp "++" (ELit (LString "i32.const ")) (EIf (EVar "b") (ELit (LString "1")) (ELit (LString "0")))) (ELit (LString "i32.ne")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCon "PLit" (PCon "LUnit")) (PVar "_occ") (PVar "env")) (ETuple (EListLit) (EListLit) (EVar "env"))) (clause ((PCon "PLit" (PCon "LChar" (PVar "c"))) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c")))))) (ELit (LString "i32.ne")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCon "PLit" (PCon "LString" (PVar "s"))) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "cmpSuffix") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_eq"))) (ELit (LInt 2))) (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $str)")))) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LString") (EVar "s")))) (EVar "cmpSuffix")) (EListLit) (EVar "env"))))) (clause ((PCon "PLit" (PCon "LFloat" (PVar "f"))) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EBinOp "++" (EVar "occ") (EApp (EVar "floatLitOperands") (EVar "f"))) (EListLit (ELit (LString "f64.ne")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "ctest") (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "ctorTestW") (EVar "prog")) (EVar "occ")) (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "c"))) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c"))) (EApp (EVar "ctorStructName") (EVar "c"))) (EListLit (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel"))))) (DoLet false false (PTuple (PVar "ft") (PVar "fb") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patTestBindCon") (EVar "prog")) (EVar "c")) (EVar "args")) (EVar "occ")) (EVar "clLabel")) (EVar "env")) (ELit (LInt 0)))) (DoExpr (ETuple (EBinOp "++" (EVar "ctest") (EVar "ft")) (EVar "fb") (EVar "env2"))))) (clause ((PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p")) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "setX") (EBinOp "++" (EVar "occ") (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x")))))) (DoLet false false (PTuple (PVar "t") (PVar "b") (PVar "env2")) (EApp (EApp (EApp (EVar "go") (EVar "p")) (EVar "occ")) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env")))) (DoExpr (ETuple (EVar "t") (EBinOp "++" (EVar "setX") (EVar "b")) (EVar "env2"))))) (clause ((PCon "PCons" (PVar "h") (PVar "t")) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "consTest") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.test (ref $C_Cons)")) (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel"))))) (DoLet false false (PVar "hSnip") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 1"))))) (DoLet false false (PVar "tSnip") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 2"))))) (DoLet false false (PTuple (PVar "ht") (PVar "hb") (PVar "env2")) (EApp (EApp (EApp (EVar "go") (EVar "h")) (EVar "hSnip")) (EVar "env"))) (DoLet false false (PTuple (PVar "tt") (PVar "tb") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "t")) (EVar "tSnip")) (EVar "env2"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "consTest") (EVar "ht")) (EVar "tt")) (EBinOp "++" (EVar "hb") (EVar "tb")) (EVar "env3"))))) (clause ((PCon "PList" (PVar "ps")) (PVar "occ") (PVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBindList") (EVar "prog")) (EVar "ps")) (EVar "occ")) (EVar "clLabel")) (EVar "env"))) (clause ((PCon "PTuple" (PVar "ps")) (PVar "occ") (PVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patTestBindTuple") (EVar "prog")) (EApp (EVar "tupleCtorName") (EApp (EVar "listLen") (EVar "ps")))) (EVar "ps")) (EVar "occ")) (EVar "clLabel")) (EVar "env")) (ELit (LInt 0)))) (clause ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl")) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "rngCmpW") (EVar "prog")) (EVar "occ")) (EApp (EVar "rngBound") (EVar "lo"))) (ELit (LString "i64.lt_s"))) (EVar "clLabel")) (EApp (EApp (EApp (EApp (EApp (EVar "rngCmpW") (EVar "prog")) (EVar "occ")) (EApp (EVar "rngBound") (EVar "hi"))) (EIf (EVar "incl") (ELit (LString "i64.gt_s")) (ELit (LString "i64.ge_s")))) (EVar "clLabel"))) (EListLit) (EVar "env"))) (clause ((PVar "other") (PVar "_occ") (PVar "_env")) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (EBinOp "++" (ELit (LString "ref-mode: unsupported clause parameter pattern ")) (EApp (EVar "ptag") (EVar "other")))) (ETuple (EListLit) (EListLit) (EVar "envEmpty")))))) (EApp (EApp (EApp (EVar "go") (EVar "pat0")) (EVar "occ0")) (EVar "env0"))))
(DTypeSig false "rngCmpW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "rngCmpW" ((PVar "prog") (PVar "occ") (PVar "bound") (PVar "cmp") (PVar "clLabel")) (EBinOp "++" (EVar "occ") (EListLit (EApp (EVar "unboxIntW") (EVar "prog")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "bound"))) (EVar "cmp") (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))))
(DTypeSig false "patTestBindList" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "patTestBindList" ((PVar "prog") (PVar "ps0") (PVar "occ0") (PVar "clLabel") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.test (ref $C_Cons)")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCons (PVar "p") (PVar "ps")) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "consTest") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.test (ref $C_Cons)")) (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel"))))) (DoLet false false (PVar "hSnip") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 1"))))) (DoLet false false (PVar "tSnip") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 2"))))) (DoLet false false (PTuple (PVar "ht") (PVar "hb") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "p")) (EVar "hSnip")) (EVar "clLabel")) (EVar "env"))) (DoLet false false (PTuple (PVar "tt") (PVar "tb") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "tSnip")) (EVar "env2"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "consTest") (EVar "ht")) (EVar "tt")) (EBinOp "++" (EVar "hb") (EVar "tb")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "ps0")) (EVar "occ0")) (EVar "env0"))))
(DTypeSig false "patTestBindTuple" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))))
(DFunDef false "patTestBindTuple" ((PVar "prog") (PVar "tc") (PVar "xs0") (PVar "occ") (PVar "clLabel") (PVar "env0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env") PWild) (ETuple (EListLit) (EListLit) (EVar "env"))) (clause ((PCons (PVar "p") (PVar "rest")) (PVar "env") (PVar "i")) (EBlock (DoLet false false (PVar "fieldSnip") (EBinOp "++" (EVar "occ") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "tc")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "tc"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))))) (DoLet false false (PTuple (PVar "ft") (PVar "fb") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "p")) (EVar "fieldSnip")) (EVar "clLabel")) (EVar "env"))) (DoLet false false (PTuple (PVar "rt") (PVar "rb") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "env2")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (ETuple (EBinOp "++" (EVar "ft") (EVar "rt")) (EBinOp "++" (EVar "fb") (EVar "rb")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0")) (EVar "i0"))))
(DTypeSig false "patTestBindCon" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))))
(DFunDef false "patTestBindCon" ((PVar "prog") (PVar "c") (PVar "xs0") (PVar "occ") (PVar "clLabel") (PVar "env0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env") PWild) (ETuple (EListLit) (EListLit) (EVar "env"))) (clause ((PCons (PVar "p") (PVar "rest")) (PVar "env") (PVar "i")) (EBlock (DoLet false false (PVar "fieldSnip") (EBinOp "++" (EVar "occ") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "c")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "c"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))))) (DoLet false false (PTuple (PVar "ft") (PVar "fb") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "p")) (EVar "fieldSnip")) (EVar "clLabel")) (EVar "env"))) (DoLet false false (PTuple (PVar "rt") (PVar "rb") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "env2")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (ETuple (EBinOp "++" (EVar "ft") (EVar "rt")) (EBinOp "++" (EVar "fb") (EVar "rb")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0")) (EVar "i0"))))
(DTypeSig true "envBind" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Env") (TyCon "Env")))))
(DFunDef false "envBind" () (EVar "WD.envBind"))
(DTypeSig true "bindPatRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))
(DFunDef false "bindPatRef" ((PVar "_prog") (PVar "env") (PCon "PWild") (PVar "_v")) (ETuple (EListLit) (EVar "env")))
(DFunDef false "bindPatRef" ((PVar "_prog") (PVar "env") (PCon "PLit" PWild) (PVar "_v")) (ETuple (EListLit) (EVar "env")))
(DFunDef false "bindPatRef" ((PVar "_prog") (PVar "env") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "v")) (ETuple (EBinOp "++" (EVar "v") (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x"))))) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env"))))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "bindConFields") (EVar "prog")) (EVar "env")) (EVar "c")) (EVar "args")) (EVar "v")))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PCons" (PVar "h") (PVar "t")) (PVar "v")) (EBlock (DoLet false false (PVar "hSnip") (EBinOp "++" (EVar "v") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 1"))))) (DoLet false false (PVar "tSnip") (EBinOp "++" (EVar "v") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 2"))))) (DoLet false false (PTuple (PVar "hb") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "h")) (EVar "hSnip"))) (DoLet false false (PTuple (PVar "tb") (PVar "env3")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env2")) (EVar "t")) (EVar "tSnip"))) (DoExpr (ETuple (EBinOp "++" (EVar "hb") (EVar "tb")) (EVar "env3")))))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PList" (PVar "ps")) (PVar "v")) (EApp (EApp (EApp (EApp (EVar "bindListPat") (EVar "prog")) (EVar "env")) (EVar "ps")) (EVar "v")))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PTuple" (PVar "ps")) (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindTupleFields") (EVar "prog")) (EVar "env")) (EApp (EVar "tupleCtorName") (EApp (EVar "listLen") (EVar "ps")))) (EVar "ps")) (EVar "v")) (ELit (LInt 0))))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p")) (PVar "v")) (EBlock (DoLet false false (PVar "setX") (EBinOp "++" (EVar "v") (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x")))))) (DoLet false false (PTuple (PVar "inner") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env"))) (EVar "p")) (EVar "v"))) (DoExpr (ETuple (EBinOp "++" (EVar "setX") (EVar "inner")) (EVar "env2")))))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "_env") (PVar "other") (PVar "_v")) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (EBinOp "++" (ELit (LString "ref-mode: unsupported pattern in match arm (variable / wildcard / constructor / literal): ")) (EApp (EVar "ptag") (EVar "other")))) (ETuple (EListLit) (EVar "envEmpty"))))
(DTypeSig false "bindListPat" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))
(DFunDef false "bindListPat" (PWild (PVar "env") (PList) PWild) (ETuple (EListLit) (EVar "env")))
(DFunDef false "bindListPat" ((PVar "prog") (PVar "env") (PCons (PVar "p") (PVar "ps")) (PVar "v")) (EBlock (DoLet false false (PVar "hSnip") (EBinOp "++" (EVar "v") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 1"))))) (DoLet false false (PVar "tSnip") (EBinOp "++" (EVar "v") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 2"))))) (DoLet false false (PTuple (PVar "hb") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "p")) (EVar "hSnip"))) (DoLet false false (PTuple (PVar "tb") (PVar "env3")) (EApp (EApp (EApp (EApp (EVar "bindListPat") (EVar "prog")) (EVar "env2")) (EVar "ps")) (EVar "tSnip"))) (DoExpr (ETuple (EBinOp "++" (EVar "hb") (EVar "tb")) (EVar "env3")))))
(DTypeSig false "bindTupleFields" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "bindTupleFields" ((PVar "prog") (PVar "env0") (PVar "tc") (PVar "xs0") (PVar "v") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList) PWild) (ETuple (EListLit) (EVar "env"))) (clause ((PVar "env") (PCons (PVar "p") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "fieldSnippet") (EBinOp "++" (EVar "v") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "tc")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "tc"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))))) (DoLet false false (PTuple (PVar "cur") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "p")) (EVar "fieldSnippet"))) (DoLet false false (PTuple (PVar "more") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (ETuple (EBinOp "++" (EVar "cur") (EVar "more")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0")) (EVar "i0"))))
(DTypeSig false "bindConFields" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "bindConFields" ((PVar "prog") (PVar "env") (PVar "c") (PVar "args") (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindConFieldsGo") (EVar "prog")) (EVar "env")) (EVar "c")) (EVar "args")) (EVar "v")) (ELit (LInt 0))))
(DTypeSig false "bindConFieldsGo" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "bindConFieldsGo" ((PVar "prog") (PVar "env0") (PVar "c") (PVar "xs0") (PVar "v") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList) PWild) (ETuple (EListLit) (EVar "env"))) (clause ((PVar "env") (PCons (PVar "p") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "fieldSnippet") (EBinOp "++" (EVar "v") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "c")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "c"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))))) (DoLet false false (PTuple (PVar "cur") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "p")) (EVar "fieldSnippet"))) (DoLet false false (PTuple (PVar "more") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (ETuple (EBinOp "++" (EVar "cur") (EVar "more")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0")) (EVar "i0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "envEmpty" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Lit" true) (mem "Pat" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "rngBound" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "wParamId" false) (mem "zipPats" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false) (mem "gapOr" false) (mem "ptag" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "rtCallW" false) (mem "unboxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "ctorArity" false) (mem "ctorOrdinal" false) (mem "ctorStructName" false) (mem "tupleCtorName" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "emitLitRef" false) (mem "floatLitOperands" false))))
(DUse false (UseGroup ("backend" "wasm_emit_switch") ((mem "ctorTestW" false))))
(DTypeSig true "bindParamAliases" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bindParamAliases" ((PVar "prog") (PVar "pats") (PVar "params")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "aliasOne") (EVar "prog"))) (EApp (EApp (EVar "zipPats") (EVar "pats")) (EVar "params"))))
(DTypeSig false "aliasOne" (TyFun (TyCon "Prog") (TyFun (TyTuple (TyCon "Pat") (TyCon "WParam")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aliasOne" (PWild (PTuple (PCon "PVar" (PVar "x") PWild PWild) (PVar "a"))) (EIf (EBinOp "==" (EApp (EVar "wParamId") (EVar "a")) (EApp (EVar "gname") (EVar "x"))) (EListLit) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EVar "a"))) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x"))))))
(DFunDef false "aliasOne" (PWild (PTuple (PCon "PWild") PWild)) (EListLit))
(DFunDef false "aliasOne" ((PVar "prog") PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "ref-mode: non-plain param in fast-path alias"))))
(DTypeSig true "clausePatCodeEnv" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "clausePatCodeEnv" ((PVar "prog") (PVar "baseEnv") (PVar "pats") (PVar "params") (PVar "clLabel")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "clausePatGo") (EVar "prog")) (EApp (EApp (EVar "zipPats") (EVar "pats")) (EVar "params"))) (EVar "clLabel")) (EListLit)) (EListLit)) (EVar "baseEnv")))
(DTypeSig false "clausePatGo" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyCon "WParam"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "clausePatGo" ((PVar "prog") (PVar "xs0") (PVar "clLabel") (PVar "tAcc0") (PVar "bAcc0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "tAcc") (PVar "bAcc") (PVar "env")) (ETuple (EVar "tAcc") (EVar "bAcc") (EVar "env"))) (clause ((PCons (PTuple (PVar "pat") (PVar "a")) (PVar "rest")) (PVar "tAcc") (PVar "bAcc") (PVar "env")) (EBlock (DoLet false false (PVar "occ") (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EVar "a"))))) (DoLet false false (PTuple (PVar "t") (PVar "b") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "pat")) (EVar "occ")) (EVar "clLabel")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "++" (EVar "tAcc") (EVar "t"))) (EBinOp "++" (EVar "bAcc") (EVar "b"))) (EVar "env2"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "tAcc0")) (EVar "bAcc0")) (EVar "env0"))))
(DTypeSig true "patTestBind" (TyFun (TyCon "Prog") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "patTestBind" ((PVar "prog") (PVar "pat0") (PVar "occ0") (PVar "clLabel") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PCon "PWild") (PVar "_occ") (PVar "env")) (ETuple (EListLit) (EListLit) (EVar "env"))) (clause ((PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "occ") (PVar "env")) (ETuple (EListLit) (EBinOp "++" (EVar "occ") (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x"))))) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env")))) (clause ((PCon "PLit" (PCon "LInt" (PVar "n"))) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EVar "occ") (EListLit (EApp (EVar "unboxIntW") (EVar "prog")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "i64.ne")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCon "PLit" (PCon "LBool" (PVar "b"))) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")) (EBinOp "++" (ELit (LString "i32.const ")) (EIf (EVar "b") (ELit (LString "1")) (ELit (LString "0")))) (ELit (LString "i32.ne")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCon "PLit" (PCon "LUnit")) (PVar "_occ") (PVar "env")) (ETuple (EListLit) (EListLit) (EVar "env"))) (clause ((PCon "PLit" (PCon "LChar" (PVar "c"))) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c")))))) (ELit (LString "i32.ne")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCon "PLit" (PCon "LString" (PVar "s"))) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "cmpSuffix") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_eq"))) (ELit (LInt 2))) (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $str)")))) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LString") (EVar "s")))) (EVar "cmpSuffix")) (EListLit) (EVar "env"))))) (clause ((PCon "PLit" (PCon "LFloat" (PVar "f"))) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EBinOp "++" (EVar "occ") (EApp (EVar "floatLitOperands") (EVar "f"))) (EListLit (ELit (LString "f64.ne")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "ctest") (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "ctorTestW") (EVar "prog")) (EVar "occ")) (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "c"))) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c"))) (EApp (EVar "ctorStructName") (EVar "c"))) (EListLit (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel"))))) (DoLet false false (PTuple (PVar "ft") (PVar "fb") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patTestBindCon") (EVar "prog")) (EVar "c")) (EVar "args")) (EVar "occ")) (EVar "clLabel")) (EVar "env")) (ELit (LInt 0)))) (DoExpr (ETuple (EBinOp "++" (EVar "ctest") (EVar "ft")) (EVar "fb") (EVar "env2"))))) (clause ((PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p")) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "setX") (EBinOp "++" (EVar "occ") (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x")))))) (DoLet false false (PTuple (PVar "t") (PVar "b") (PVar "env2")) (EApp (EApp (EApp (EVar "go") (EVar "p")) (EVar "occ")) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env")))) (DoExpr (ETuple (EVar "t") (EBinOp "++" (EVar "setX") (EVar "b")) (EVar "env2"))))) (clause ((PCon "PCons" (PVar "h") (PVar "t")) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "consTest") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.test (ref $C_Cons)")) (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel"))))) (DoLet false false (PVar "hSnip") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 1"))))) (DoLet false false (PVar "tSnip") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 2"))))) (DoLet false false (PTuple (PVar "ht") (PVar "hb") (PVar "env2")) (EApp (EApp (EApp (EVar "go") (EVar "h")) (EVar "hSnip")) (EVar "env"))) (DoLet false false (PTuple (PVar "tt") (PVar "tb") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "t")) (EVar "tSnip")) (EVar "env2"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "consTest") (EVar "ht")) (EVar "tt")) (EBinOp "++" (EVar "hb") (EVar "tb")) (EVar "env3"))))) (clause ((PCon "PList" (PVar "ps")) (PVar "occ") (PVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBindList") (EVar "prog")) (EVar "ps")) (EVar "occ")) (EVar "clLabel")) (EVar "env"))) (clause ((PCon "PTuple" (PVar "ps")) (PVar "occ") (PVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "patTestBindTuple") (EVar "prog")) (EApp (EVar "tupleCtorName") (EApp (EVar "listLen") (EVar "ps")))) (EVar "ps")) (EVar "occ")) (EVar "clLabel")) (EVar "env")) (ELit (LInt 0)))) (clause ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl")) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "rngCmpW") (EVar "prog")) (EVar "occ")) (EApp (EVar "rngBound") (EVar "lo"))) (ELit (LString "i64.lt_s"))) (EVar "clLabel")) (EApp (EApp (EApp (EApp (EApp (EVar "rngCmpW") (EVar "prog")) (EVar "occ")) (EApp (EVar "rngBound") (EVar "hi"))) (EIf (EVar "incl") (ELit (LString "i64.gt_s")) (ELit (LString "i64.ge_s")))) (EVar "clLabel"))) (EListLit) (EVar "env"))) (clause ((PVar "other") (PVar "_occ") (PVar "_env")) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (EBinOp "++" (ELit (LString "ref-mode: unsupported clause parameter pattern ")) (EApp (EVar "ptag") (EVar "other")))) (ETuple (EListLit) (EListLit) (EVar "envEmpty")))))) (EApp (EApp (EApp (EVar "go") (EVar "pat0")) (EVar "occ0")) (EVar "env0"))))
(DTypeSig false "rngCmpW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "rngCmpW" ((PVar "prog") (PVar "occ") (PVar "bound") (PVar "cmp") (PVar "clLabel")) (EBinOp "++" (EVar "occ") (EListLit (EApp (EVar "unboxIntW") (EVar "prog")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "bound"))) (EVar "cmp") (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))))
(DTypeSig false "patTestBindList" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "patTestBindList" ((PVar "prog") (PVar "ps0") (PVar "occ0") (PVar "clLabel") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "occ") (PVar "env")) (ETuple (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.test (ref $C_Cons)")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel")))) (EListLit) (EVar "env"))) (clause ((PCons (PVar "p") (PVar "ps")) (PVar "occ") (PVar "env")) (EBlock (DoLet false false (PVar "consTest") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.test (ref $C_Cons)")) (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "clLabel"))))) (DoLet false false (PVar "hSnip") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 1"))))) (DoLet false false (PVar "tSnip") (EBinOp "++" (EVar "occ") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 2"))))) (DoLet false false (PTuple (PVar "ht") (PVar "hb") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "p")) (EVar "hSnip")) (EVar "clLabel")) (EVar "env"))) (DoLet false false (PTuple (PVar "tt") (PVar "tb") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "tSnip")) (EVar "env2"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "consTest") (EVar "ht")) (EVar "tt")) (EBinOp "++" (EVar "hb") (EVar "tb")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "ps0")) (EVar "occ0")) (EVar "env0"))))
(DTypeSig false "patTestBindTuple" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))))
(DFunDef false "patTestBindTuple" ((PVar "prog") (PVar "tc") (PVar "xs0") (PVar "occ") (PVar "clLabel") (PVar "env0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env") PWild) (ETuple (EListLit) (EListLit) (EVar "env"))) (clause ((PCons (PVar "p") (PVar "rest")) (PVar "env") (PVar "i")) (EBlock (DoLet false false (PVar "fieldSnip") (EBinOp "++" (EVar "occ") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "tc")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "tc"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))))) (DoLet false false (PTuple (PVar "ft") (PVar "fb") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "p")) (EVar "fieldSnip")) (EVar "clLabel")) (EVar "env"))) (DoLet false false (PTuple (PVar "rt") (PVar "rb") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "env2")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (ETuple (EBinOp "++" (EVar "ft") (EVar "rt")) (EBinOp "++" (EVar "fb") (EVar "rb")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0")) (EVar "i0"))))
(DTypeSig false "patTestBindCon" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))))
(DFunDef false "patTestBindCon" ((PVar "prog") (PVar "c") (PVar "xs0") (PVar "occ") (PVar "clLabel") (PVar "env0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env") PWild) (ETuple (EListLit) (EListLit) (EVar "env"))) (clause ((PCons (PVar "p") (PVar "rest")) (PVar "env") (PVar "i")) (EBlock (DoLet false false (PVar "fieldSnip") (EBinOp "++" (EVar "occ") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "c")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "c"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))))) (DoLet false false (PTuple (PVar "ft") (PVar "fb") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "p")) (EVar "fieldSnip")) (EVar "clLabel")) (EVar "env"))) (DoLet false false (PTuple (PVar "rt") (PVar "rb") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "env2")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (ETuple (EBinOp "++" (EVar "ft") (EVar "rt")) (EBinOp "++" (EVar "fb") (EVar "rb")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0")) (EVar "i0"))))
(DTypeSig true "envBind" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Env") (TyCon "Env")))))
(DFunDef false "envBind" () (EVar "WD.envBind"))
(DTypeSig true "bindPatRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))
(DFunDef false "bindPatRef" ((PVar "_prog") (PVar "env") (PCon "PWild") (PVar "_v")) (ETuple (EListLit) (EVar "env")))
(DFunDef false "bindPatRef" ((PVar "_prog") (PVar "env") (PCon "PLit" PWild) (PVar "_v")) (ETuple (EListLit) (EVar "env")))
(DFunDef false "bindPatRef" ((PVar "_prog") (PVar "env") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "v")) (ETuple (EBinOp "++" (EVar "v") (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x"))))) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env"))))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "bindConFields") (EVar "prog")) (EVar "env")) (EVar "c")) (EVar "args")) (EVar "v")))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PCons" (PVar "h") (PVar "t")) (PVar "v")) (EBlock (DoLet false false (PVar "hSnip") (EBinOp "++" (EVar "v") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 1"))))) (DoLet false false (PVar "tSnip") (EBinOp "++" (EVar "v") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 2"))))) (DoLet false false (PTuple (PVar "hb") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "h")) (EVar "hSnip"))) (DoLet false false (PTuple (PVar "tb") (PVar "env3")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env2")) (EVar "t")) (EVar "tSnip"))) (DoExpr (ETuple (EBinOp "++" (EVar "hb") (EVar "tb")) (EVar "env3")))))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PList" (PVar "ps")) (PVar "v")) (EApp (EApp (EApp (EApp (EVar "bindListPat") (EVar "prog")) (EVar "env")) (EVar "ps")) (EVar "v")))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PTuple" (PVar "ps")) (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindTupleFields") (EVar "prog")) (EVar "env")) (EApp (EVar "tupleCtorName") (EApp (EVar "listLen") (EVar "ps")))) (EVar "ps")) (EVar "v")) (ELit (LInt 0))))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "env") (PCon "PAs" (PVar "x") PWild (PVar "bid") (PVar "p")) (PVar "v")) (EBlock (DoLet false false (PVar "setX") (EBinOp "++" (EVar "v") (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "x")))))) (DoLet false false (PTuple (PVar "inner") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env"))) (EVar "p")) (EVar "v"))) (DoExpr (ETuple (EBinOp "++" (EVar "setX") (EVar "inner")) (EVar "env2")))))
(DFunDef false "bindPatRef" ((PVar "prog") (PVar "_env") (PVar "other") (PVar "_v")) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (EBinOp "++" (ELit (LString "ref-mode: unsupported pattern in match arm (variable / wildcard / constructor / literal): ")) (EApp (EVar "ptag") (EVar "other")))) (ETuple (EListLit) (EVar "envEmpty"))))
(DTypeSig false "bindListPat" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))
(DFunDef false "bindListPat" (PWild (PVar "env") (PList) PWild) (ETuple (EListLit) (EVar "env")))
(DFunDef false "bindListPat" ((PVar "prog") (PVar "env") (PCons (PVar "p") (PVar "ps")) (PVar "v")) (EBlock (DoLet false false (PVar "hSnip") (EBinOp "++" (EVar "v") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 1"))))) (DoLet false false (PVar "tSnip") (EBinOp "++" (EVar "v") (EListLit (ELit (LString "ref.cast (ref $C_Cons)")) (ELit (LString "struct.get $C_Cons 2"))))) (DoLet false false (PTuple (PVar "hb") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "p")) (EVar "hSnip"))) (DoLet false false (PTuple (PVar "tb") (PVar "env3")) (EApp (EApp (EApp (EApp (EVar "bindListPat") (EVar "prog")) (EVar "env2")) (EVar "ps")) (EVar "tSnip"))) (DoExpr (ETuple (EBinOp "++" (EVar "hb") (EVar "tb")) (EVar "env3")))))
(DTypeSig false "bindTupleFields" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "bindTupleFields" ((PVar "prog") (PVar "env0") (PVar "tc") (PVar "xs0") (PVar "v") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList) PWild) (ETuple (EListLit) (EVar "env"))) (clause ((PVar "env") (PCons (PVar "p") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "fieldSnippet") (EBinOp "++" (EVar "v") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "tc")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "tc"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))))) (DoLet false false (PTuple (PVar "cur") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "p")) (EVar "fieldSnippet"))) (DoLet false false (PTuple (PVar "more") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (ETuple (EBinOp "++" (EVar "cur") (EVar "more")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0")) (EVar "i0"))))
(DTypeSig false "bindConFields" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "bindConFields" ((PVar "prog") (PVar "env") (PVar "c") (PVar "args") (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindConFieldsGo") (EVar "prog")) (EVar "env")) (EVar "c")) (EVar "args")) (EVar "v")) (ELit (LInt 0))))
(DTypeSig false "bindConFieldsGo" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "bindConFieldsGo" ((PVar "prog") (PVar "env0") (PVar "c") (PVar "xs0") (PVar "v") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList) PWild) (ETuple (EListLit) (EVar "env"))) (clause ((PVar "env") (PCons (PVar "p") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "fieldSnippet") (EBinOp "++" (EVar "v") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "c")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "c"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))))) (DoLet false false (PTuple (PVar "cur") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "p")) (EVar "fieldSnippet"))) (DoLet false false (PTuple (PVar "more") (PVar "env3")) (EApp (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (ETuple (EBinOp "++" (EVar "cur") (EVar "more")) (EVar "env3"))))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0")) (EVar "i0"))))
